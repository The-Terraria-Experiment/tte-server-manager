import type { APIGatewayProxyResult, Context } from "aws-lambda";
import type { AuthorizedEvent } from "../../../shared/types/APIGatewayTypes.js";
import { S3Dao } from "../shared/aws/S3.js";
import { ResponseUtil } from "../shared/utils/core/APIResponse.js";
import { Permissions } from "../shared/utils/core/Perms.js";
import { instanceTimelapsePrefix, parseFrameKey, TIMELAPSE_RETENTION_DAYS } from "../shared/utils/tshock/WorldTimelapse.js";

/**
 * Pages walked before giving up. 7 days of 2-minute frames is ~5,000 per world, and an instance
 * rarely runs more than a couple of worlds a week, so this is several times what can exist.
 */
const MAX_PAGES = 30;

type WorldSummary = {
	world: string,
	frameCount: number,
	totalBytes: number,
	firstAt: number,
	lastAt: number,
};

/**
 * Every world on this instance that has frames in S3, with a count and date range each. Built from
 * one listing of the instance's prefix; no object is opened.
 *
 * Deliberately not gated on the server type: the frames are in S3 regardless, and listing them is
 * harmless on a server that has none.
 */
export const listTimelapseWorlds = async (event: AuthorizedEvent, context: Context): Promise<APIGatewayProxyResult> => {
	void context;

	const serverId = event.pathParameters?.id;
	if (!serverId) {
		return ResponseUtil.ValidationError("Server ID is required");
	}

	await Permissions.ValidateResourceAccess(event, `server::${serverId}`);

	const bucket = process.env.S3_LOGS_BUCKET_NAME;
	if (!bucket) {
		return ResponseUtil.Error("Timelapse storage is not configured", 500, "MISSING_CONFIG");
	}

	const S3 = new S3Dao();
	const prefix = instanceTimelapsePrefix(serverId);
	const worlds = new Map<string, WorldSummary>();

	let cursor: string | null = null;
	let truncated = false;

	for (let page = 0; page < MAX_PAGES; page++) {
		const listing: Awaited<ReturnType<S3Dao["ListObjectsPage"]>> = await S3.ListObjectsPage(bucket, {
			prefix,
			...(cursor ? { continuationToken: cursor } : {}),
		});

		for (const object of listing.objects) {
			const frame = parseFrameKey(serverId, object.key, object.size);
			if (!frame) continue;

			const summary = worlds.get(frame.world);
			if (summary) {
				summary.frameCount++;
				summary.totalBytes += frame.size;
				summary.firstAt = Math.min(summary.firstAt, frame.capturedAt);
				summary.lastAt = Math.max(summary.lastAt, frame.capturedAt);
			} else {
				worlds.set(frame.world, {
					world: frame.world,
					frameCount: 1,
					totalBytes: frame.size,
					firstAt: frame.capturedAt,
					lastAt: frame.capturedAt,
				});
			}
		}

		cursor = listing.nextToken;
		if (!cursor) break;
		truncated = page === MAX_PAGES - 1;
	}

	return ResponseUtil.Success({
		serverId,
		// Most recently active first: the world being played is the one anyone opens this for.
		worlds: [...worlds.values()].sort((a, b) => b.lastAt - a.lastAt),
		retentionDays: TIMELAPSE_RETENTION_DAYS,
		truncated,
	});
};
