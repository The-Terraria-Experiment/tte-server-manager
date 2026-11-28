import type { Context } from "aws-lambda";
import type { AuthorizedEvent } from "../../../shared/types/APIGatewayTypes.js";
import { DynamoDao } from "../shared/aws/DynamoDB.js";
import { Ec2Dao, InstanceState } from "../shared/aws/EC2.js";
import { SsmDao, isInstanceNotReadyForSsm, isSsmPollTimeout } from "../shared/aws/SSM.js";
import { ResponseUtil } from "../shared/utils/core/APIResponse.js";
import { Permissions } from "../shared/utils/core/Perms.js";
import { blockIfUnsupported } from "../shared/utils/instance/ServerFlavor.js";
import {
	TIMELAPSE_INTERVAL_BOUNDS,
	TIMELAPSE_RETENTION_DAYS,
	TIMELAPSE_SSM_POLL,
	buildTimelapseStatusCommand,
	isTimelapseNotInstalled,
	parseTimelapseStatus,
	toTimelapseConfig,
	type TimelapseStatus,
} from "../shared/utils/tshock/WorldTimelapse.js";

const DB = new DynamoDao();
const EC2 = new Ec2Dao();
const SSM = new SsmDao();

/**
 * Reads the timelapse settings. The default read is Dynamo only and costs the box nothing;
 * `?verify=true` also asks the box's uploader for its live state, for the tile's refresh button.
 * Same split as `readMetricsConfig`, and `configured` exists for the same reason: an instance with
 * nothing saved gets defaults back, which would otherwise read as a real setting.
 */
export const readTimelapseConfig = async (event: AuthorizedEvent, context: Context) => {
	void context;

	const serverId = event.pathParameters?.id;
	if (!serverId) {
		return ResponseUtil.ValidationError("Server ID is required");
	}

	await Permissions.ValidateResourceAccess(event, `server::${serverId}`);

	const unsupported = await blockIfUnsupported(serverId, "timelapse");
	if (unsupported) return unsupported;

	const row = await DB.GetItem(process.env.INSTANCE_TABLE_NAME as string, `inst#${serverId}`);
	const stored = row?.timelapseConfig as Record<string, unknown> | undefined;
	const config = toTimelapseConfig(stored);

	let actual: TimelapseStatus | null = null;
	let unreachable: string | null = null;

	if (event.queryStringParameters?.verify === "true") {
		const { state } = await EC2.GetInstanceStatus(serverId);

		if (state !== InstanceState.RUNNING) {
			unreachable = "instance-offline";
		} else {
			try {
				const result = await SSM.ExecuteCommandGetResult(
					serverId,
					buildTimelapseStatusCommand(),
					TIMELAPSE_SSM_POLL.intervalMs,
					TIMELAPSE_SSM_POLL.maxPolls,
				);
				actual = parseTimelapseStatus(result);
				if (!actual || !actual.installed) {
					unreachable = "uploader-not-installed";
				}
			} catch (error) {
				if (isInstanceNotReadyForSsm(error)) {
					unreachable = "ssm-not-ready";
				} else if (isTimelapseNotInstalled(error)) {
					unreachable = "uploader-not-installed";
				} else if (isSsmPollTimeout(error)) {
					unreachable = "ssm-timeout";
				} else {
					throw error;
				}
			}
		}
	}

	return ResponseUtil.Success({
		serverId,
		config: { enabled: config.enabled, intervalMinutes: config.intervalMinutes },
		configured: Boolean(stored),
		appliedAt: config.appliedAt ?? null,
		appliedBy: config.appliedBy ?? null,
		actual,
		unreachable,
		drift: actual && actual.installed ? actual.enabled !== config.enabled : null,
		retentionDays: TIMELAPSE_RETENTION_DAYS,
		bounds: TIMELAPSE_INTERVAL_BOUNDS,
	});
};
