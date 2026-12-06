import type { Context } from "aws-lambda";
import type { AuthorizedEvent } from "../../../shared/types/APIGatewayTypes.js";
import { FUNC_NAMES } from "../shared/constants.js";
import { CWLogger } from "../shared/aws/CloudWatch.js";
import { DynamoDao } from "../shared/aws/DynamoDB.js";
import { Ec2Dao, InstanceState } from "../shared/aws/EC2.js";
import { SsmDao, isInstanceNotReadyForSsm, isSsmPollTimeout } from "../shared/aws/SSM.js";
import { ResponseUtil } from "../shared/utils/core/APIResponse.js";
import { Permissions } from "../shared/utils/core/Perms.js";
import { Parsers } from "../shared/utils/core/Parsers.js";
import { blockIfShutdownInProgress } from "../shared/utils/jobs/ShutdownJob.js";
import { blockIfUnsupported } from "../shared/utils/instance/ServerFlavor.js";
import { TShockAPI } from "../shared/utils/tshock/TShockAPI.js";
import { patchTShockSettings } from "../shared/utils/tshock/TShockConfig.js";
import {
	TIMELAPSE_INTERVAL_BOUNDS,
	TIMELAPSE_KEEP_FOR_MINUTES,
	TIMELAPSE_RETENTION_DAYS,
	TIMELAPSE_SSM_POLL,
	buildTimelapseApplyCommand,
	isTimelapseNotInstalled,
	parseTimelapseStatus,
	toTimelapseConfig,
	tshockBackupDir,
	validateTimelapseConfig,
	type TimelapseRestore,
	type TimelapseStatus,
} from "../shared/utils/tshock/WorldTimelapse.js";

const DB = new DynamoDao();
const EC2 = new Ec2Dao();
const SSM = new SsmDao();

/** TShock's own defaults, for a config.json that never set these keys. */
const TSHOCK_DEFAULT_BACKUP_INTERVAL = 10;
const TSHOCK_DEFAULT_BACKUP_KEEP_FOR = 240;

const toInt = (value: unknown, fallback: number): number =>
	typeof value === "number" && Number.isInteger(value) ? value : fallback;

/**
 * Turns world timelapse on or off for a TShock server, or changes how often it takes a frame.
 *
 * Two things change, in this order, and Dynamo is written only once both have:
 *   1. The box's uploader (`tte-timelapse-ctl apply`), over SSM. Done first because it is the step
 *      most likely to fail -- an instance provisioned before timelapse existed has no uploader.
 *   2. TShock's `BackupInterval` and `BackupKeepFor` in config.json (S3, then synced to the box), and
 *      a config reload so a running server picks them up now rather than at its next launch.
 *
 * Switching on records what those two settings held first; switching off puts them back. Those
 * backups are also the server's crash recovery, so switching off must not leave them at a 2-minute
 * cadence, nor at 0 ("never back up").
 *
 * Refused for a stopped instance, like the metrics config: nothing re-applies a stored setting at
 * boot, so storing one the box never received would leave the tile describing something untrue.
 */
export const writeTimelapseConfig = async (event: AuthorizedEvent, context: Context) => {
	void context;

	const serverId = event.pathParameters?.id;
	if (!serverId) {
		return ResponseUtil.ValidationError("Server ID is required");
	}

	await Permissions.ValidateResourceAccess(event, `server::${serverId}`);

	const blocked = await blockIfShutdownInProgress(serverId);
	if (blocked) return blocked;

	const unsupported = await blockIfUnsupported(serverId, "timelapse");
	if (unsupported) return unsupported;

	const tableName = process.env.INSTANCE_TABLE_NAME;
	if (!tableName) {
		return ResponseUtil.Error("INSTANCE_TABLE_NAME environment variable is required", 500, "MISSING_CONFIG");
	}

	const { valid, errors, config } = validateTimelapseConfig(event.parsedBody);
	if (!valid || !config) {
		return ResponseUtil.ValidationError("Invalid timelapse configuration", { errors, bounds: TIMELAPSE_INTERVAL_BOUNDS });
	}

	const { state, privateIp } = await EC2.GetInstanceStatus(serverId);
	if (state !== InstanceState.RUNNING) {
		return ResponseUtil.Error(
			"The instance must be running to change its timelapse settings.",
			409,
			"INSTANCE_NOT_RUNNING",
		);
	}

	const userId = Parsers.GetUserSub(event) ?? "unknown";
	const resource = `${event.httpMethod ?? "unknown method"}: ${event.path ?? "unknown path"}`;

	const row = await DB.GetItem(tableName, `inst#${serverId}`);
	const stored = toTimelapseConfig(row?.timelapseConfig);
	const wasEnabled = Boolean(row?.timelapseConfig) && stored.enabled;

	// --- 1. the uploader on the box ---------------------------------------------------------------

	let status: TimelapseStatus | null;
	try {
		const result = await SSM.ExecuteCommandGetResult(
			serverId,
			buildTimelapseApplyCommand(config.enabled, tshockBackupDir()),
			TIMELAPSE_SSM_POLL.intervalMs,
			TIMELAPSE_SSM_POLL.maxPolls,
		);
		status = parseTimelapseStatus(result);
	} catch (error) {
		if (isInstanceNotReadyForSsm(error)) {
			return ResponseUtil.Error(
				"The instance is still starting up. Please wait a moment and try again.",
				409,
				"SSM_NOT_READY",
			);
		}
		if (isTimelapseNotInstalled(error)) {
			return notInstalled();
		}
		if (isSsmPollTimeout(error)) {
			// Still running on the box; nothing has been recorded, so saving again is safe.
			return ResponseUtil.Error(
				"The instance took too long to answer. Refresh in a moment to see whether the change applied, then save again if not.",
				409,
				"APPLY_STILL_RUNNING",
			);
		}
		throw error;
	}

	if (!status || !status.installed) {
		return notInstalled();
	}

	// --- 2. TShock's backup settings --------------------------------------------------------------

	let restore: TimelapseRestore | undefined = stored.restore;
	let settingsChanged = false;

	try {
		if (config.enabled) {
			const previous = await patchTShockSettings(
				serverId,
				{ BackupInterval: config.intervalMinutes, BackupKeepFor: TIMELAPSE_KEEP_FOR_MINUTES },
				TIMELAPSE_SSM_POLL,
			);
			settingsChanged = true;

			if (!wasEnabled) {
				restore = {
					backupInterval: toInt(previous.BackupInterval, TSHOCK_DEFAULT_BACKUP_INTERVAL),
					backupKeepFor: toInt(previous.BackupKeepFor, TSHOCK_DEFAULT_BACKUP_KEEP_FOR),
				};
			}
		} else if (wasEnabled && restore) {
			await patchTShockSettings(
				serverId,
				{ BackupInterval: restore.backupInterval, BackupKeepFor: restore.backupKeepFor },
				TIMELAPSE_SSM_POLL,
			);
			settingsChanged = true;
			restore = undefined;
		}
	} catch (error: any) {
		await CWLogger.Action(FUNC_NAMES.SERV_MGR, {
			userId,
			action: "write-timelapse-config",
			status: "error",
			resource,
			details: { serverId, config, stage: "tshock-settings", error: error?.message, uploader: status },
		});

		// The uploader has already changed, so the tile's verify read will show it; say which half
		// didn't happen rather than a bare failure.
		return ResponseUtil.Error(
			`The uploader was ${config.enabled ? "switched on" : "switched off"}, but TShock's backup settings could not be updated: ${error?.message ?? "unknown error"}. Save again to retry.`,
			502,
			"TSHOCK_SETTINGS_FAILED",
		);
	}

	// Best effort. A refused connection means no server is running, which is fine: it reads the new
	// config.json when it next launches. Anything else is logged but doesn't fail the save, since the
	// settings are in place and a manual reload or relaunch applies them.
	let reloadError: string | null = null;
	if (settingsChanged && privateIp && privateIp !== "PENDING") {
		try {
			await new TShockAPI(privateIp).APIRequest(userId, "/v3/server/reload");
		} catch (error: any) {
			reloadError = error?.message ?? "unknown error";
		}
	}

	const appliedAt = new Date().toISOString();

	await DB.UpdateItem(tableName, `inst#${serverId}`, {
		updates: {
			timelapseConfig: {
				enabled: config.enabled,
				intervalMinutes: config.intervalMinutes,
				...(restore ? { restore } : {}),
				appliedAt,
				appliedBy: userId,
			},
			updatedAt: appliedAt,
		},
	});

	await CWLogger.Action(FUNC_NAMES.SERV_MGR, {
		userId,
		action: "write-timelapse-config",
		status: "ok",
		resource,
		details: { serverId, config, wasEnabled, restore, reloadError, uploader: status },
	});

	return ResponseUtil.Success({
		serverId,
		config,
		configured: true,
		appliedAt,
		appliedBy: userId,
		actual: status,
		retentionDays: TIMELAPSE_RETENTION_DAYS,
		reloadError,
	});
};

const notInstalled = () => ResponseUtil.Error(
	"The timelapse uploader is not installed on this instance. Re-run setup.sh with --only timelapse.",
	409,
	"UPLOADER_NOT_INSTALLED",
);
