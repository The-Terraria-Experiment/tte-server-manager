import type { APIGatewayProxyResult, Context } from "aws-lambda";
import type { AuthorizedEvent } from "../../../shared/types/APIGatewayTypes.js";
import { FUNC_NAMES } from "../shared/constants.js";
import { CWLogger } from "../shared/aws/CloudWatch.js";
import { S3Dao } from "../shared/aws/S3.js";
import { ResponseUtil } from "../shared/utils/core/APIResponse.js";
import { Permissions } from "../shared/utils/core/Perms.js";
import { Parsers } from "../shared/utils/core/Parsers.js";
import {
	TIMELAPSE_RETENTION_DAYS,
	formatFrameTimestamp,
	isFrameTimestamp,
	parseFrameKey,
	worldPrefix,
} from "../shared/utils/tshock/WorldTimelapse.js";

/**
 * Frames signed per call. A signed URL with the session token is ~1.5KB, so this keeps a page well
 * under Lambda's 6MB response limit -- which a whole week of 2-minute frames (~5,000) would not be.
 * The frontend walks pages with `after` and joins them into one curl config file.
 */
const PAGE_SIZE = 500;

/**
 * Requested link lifetime. S3 honours it only while the credentials that signed it are valid, and
 * the lambda's are temporary, so links usually die sooner. The UI says "a few hours" for that reason.
 */
const LINK_TTL_SEC = 12 * 3600;

const parseEpoch = (value: string | undefined): number | null | undefined => {
	if (value === undefined || value === "") return undefined;
	const n = Number(value);
	return Number.isInteger(n) && n >= 0 ? n : null;
};

/**
 * Signed download links for one world's frames, oldest first, optionally within `from`..`to` (epoch
 * seconds, inclusive). Pass the previous page's `next` as `after` to continue.
 *
 * Paged with S3's `StartAfter` rather than a continuation token, so each call is stateless and the
 * cursor is just a frame timestamp the client can read.
 */
export const getTimelapseDownload = async (event: AuthorizedEvent, context: Context): Promise<APIGatewayProxyResult> => {
	void context;

	const serverId = event.pathParameters?.id;
	if (!serverId) {
		return ResponseUtil.ValidationError("Server ID is required");
	}

	await Permissions.ValidateResourceAccess(event, `server::${serverId}`);

	const query = event.queryStringParameters ?? {};
	const world = query.world;
	if (!world) {
		return ResponseUtil.ValidationError("A world name is required");
	}

	const from = parseEpoch(query.from);
	const to = parseEpoch(query.to);
	if (from === null || to === null) {
		return ResponseUtil.ValidationError("from and to must be epoch seconds");
	}
	if (from !== undefined && to !== undefined && from > to) {
		return ResponseUtil.ValidationError("from must not be after to");
	}

	const after = query.after;
	if (after !== undefined && !isFrameTimestamp(after)) {
		return ResponseUtil.ValidationError("after must be a frame timestamp from a previous page");
	}

	const bucket = process.env.S3_LOGS_BUCKET_NAME;
	if (!bucket) {
		return ResponseUtil.Error("Timelapse storage is not configured", 500, "MISSING_CONFIG");
	}

	const prefix = worldPrefix(serverId, world);

	// Exclusive, hence `from - 1`: the key one second earlier sorts just before a frame taken at `from`.
	let startAfter: string | undefined;
	if (after) {
		startAfter = `${prefix}${after}.wld`;
	} else if (from !== undefined && from > 0) {
		startAfter = `${prefix}${formatFrameTimestamp(from - 1)}.wld`;
	}

	const S3 = new S3Dao();
	const listing = await S3.ListObjectsPage(bucket, {
		prefix,
		maxKeys: PAGE_SIZE,
		...(startAfter ? { startAfter } : {}),
	});

	const frames = [];
	let pastEnd = false;
	for (const object of listing.objects) {
		const frame = parseFrameKey(serverId, object.key, object.size);
		if (!frame) continue;
		if (to !== undefined && frame.capturedAt > to) {
			pastEnd = true;
			break;
		}
		frames.push(frame);
	}

	const signed = await Promise.all(frames.map(async (frame) => ({
		fileName: frame.fileName,
		timestamp: frame.timestamp,
		capturedAt: frame.capturedAt,
		size: frame.size,
		url: await S3.GetSignedDownloadUrl(bucket, frame.key, LINK_TTL_SEC, frame.fileName),
	})));

	const last = signed[signed.length - 1];
	const next = !pastEnd && listing.nextToken && last ? last.timestamp : null;

	// Only the first page is logged: one line per download, not one per 500 frames of it.
	if (!after) {
		await CWLogger.Action(FUNC_NAMES.SERV_MGR, {
			userId: Parsers.GetUserSub(event),
			action: "timelapse-download",
			status: "ok",
			resource: `${event.httpMethod ?? "unknown method"}: ${event.path ?? "unknown path"}`,
			details: { serverId, world, from, to, firstPage: signed.length, more: Boolean(next) },
		});
	}

	return ResponseUtil.Success({
		serverId,
		world,
		frames: signed,
		next,
		linksRequestedUntil: Math.floor(Date.now() / 1000) + LINK_TTL_SEC,
		retentionDays: TIMELAPSE_RETENTION_DAYS,
	});
};
