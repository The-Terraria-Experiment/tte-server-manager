/**
 * World timelapses: periodic copies of a TShock world file, kept in S3 for someone to render.
 *
 * Nothing here captures anything. TShock's own BackupManager saves the world to a new file every
 * `BackupInterval` minutes (`<tshock>/backups/<World>.wld.<timestamp>.bak`), and an uploader on the
 * box (`src/instance-scripts/timelapse/`) ships each one to:
 *
 *   s3://{S3_LOGS_BUCKET_NAME}/timelapse/{instanceId}/{encoded world}/{yyyy-MM-ddTHH.mm.ssZ}.wld
 *
 * This module is the lambda side: the control-plane helpers for the box's `tte-timelapse-ctl`
 * (same shape as `InstanceMetrics.ts`), the TShock settings that set the capture rate, and the key
 * layout the read endpoints list and sign.
 *
 * Frames are deleted 7 days after upload by an S3 lifecycle rule on `timelapse/`, set out of band.
 * {@link TIMELAPSE_RETENTION_DAYS} only *describes* that rule to the UI; changing it changes nothing
 * in S3.
 */

import type { SsmCommandResult } from "../../aws/SSM.js";
import { decodePlayerSegment, encodePlayerSegment } from "./InventoryArchive.js";

export const TIMELAPSE_CTL = "/usr/local/bin/tte-timelapse-ctl";

export const TIMELAPSE_PREFIX = "timelapse";

/** Mirrors the lifecycle rule on `{logs bucket}/timelapse/`. See the module note. */
export const TIMELAPSE_RETENTION_DAYS = 7;

/**
 * Minutes between frames. Mirrored by `INTERVAL_BOUNDS` in `WorldTimelapse.vue`. There is no copy in
 * the box scripts: the interval is TShock's `BackupInterval`, which only the lambda writes.
 */
export const TIMELAPSE_INTERVAL_BOUNDS = { min: 2, max: 60 } as const;

export const DEFAULT_TIMELAPSE_CONFIG: TimelapseConfig = {
	enabled: false,
	intervalMinutes: 5,
};

/**
 * `BackupKeepFor` while timelapse is on: how long TShock keeps a backup on disk before deleting it.
 * The uploader runs every 2 minutes, so this only has to outlast an upload backlog. It is set rather
 * than left alone because the stock value can be 0, which means "never delete" -- at a frame every
 * 2 minutes that fills the disk.
 */
export const TIMELAPSE_KEEP_FOR_MINUTES = 240;

/**
 * SSM poll budget for each leg of a timelapse action. The config write makes two SSM round trips
 * (the ctl apply, then the config.json sync) behind API Gateway's 29s integration timeout, so each
 * gets 8s rather than the 20s a single-leg metrics action gets.
 */
export const TIMELAPSE_SSM_POLL = { intervalMs: 1000, maxPolls: 8 } as const;

/** Desired state, as stored on the `inst#<id>` row (`timelapseConfig`). */
export type TimelapseConfig = {
	enabled: boolean,
	intervalMinutes: number,
};

/**
 * What `BackupInterval`/`BackupKeepFor` held before timelapse first switched them, so switching off
 * can put them back. Captured on the off->on transition only, so re-saving while on can't overwrite
 * the originals with our own values.
 */
export type TimelapseRestore = {
	backupInterval: number,
	backupKeepFor: number,
};

export type StoredTimelapseConfig = TimelapseConfig & {
	restore?: TimelapseRestore,
	appliedAt?: string,
	appliedBy?: string,
};

/** Live state as reported by `tte-timelapse-ctl status`. */
export type TimelapseStatus = {
	installed: boolean,
	enabled: boolean,
	active: boolean,
	backupDir: string,
	/** False until TShock takes its first backup with this layout, or when `TSHOCK_WD` is wrong. */
	backupDirExists: boolean,
	/** Frames on disk that haven't been uploaded or skipped as duplicates yet. */
	pendingFrames: number,
	/** Epoch seconds of the last upload run, or 0. */
	lastUploadAt: number,
	/** Epoch seconds of the newest frame dealt with, across every world, or 0. */
	lastFrameAt: number,
};

const isInt = (value: unknown): value is number => typeof value === "number" && Number.isInteger(value);

export function validateTimelapseConfig(input: unknown): { valid: boolean, errors: string[], config?: TimelapseConfig } {
	if (!input || typeof input !== "object" || Array.isArray(input)) {
		return { valid: false, errors: ["config must be an object"] };
	}

	const raw = input as Record<string, unknown>;
	const errors: string[] = [];

	if (typeof raw.enabled !== "boolean") {
		errors.push("enabled must be a boolean");
	}

	const { min, max } = TIMELAPSE_INTERVAL_BOUNDS;
	if (!isInt(raw.intervalMinutes)) {
		errors.push("intervalMinutes must be a whole number");
	} else if (raw.intervalMinutes < min || raw.intervalMinutes > max) {
		errors.push(`intervalMinutes must be between ${min} and ${max}`);
	}

	if (errors.length > 0) {
		return { valid: false, errors };
	}

	return {
		valid: true,
		errors: [],
		config: { enabled: raw.enabled as boolean, intervalMinutes: raw.intervalMinutes as number },
	};
}

/** Coerces the stored attribute, falling back per field. */
export function toTimelapseConfig(stored: unknown): StoredTimelapseConfig {
	if (!stored || typeof stored !== "object" || Array.isArray(stored)) {
		return { ...DEFAULT_TIMELAPSE_CONFIG };
	}

	const raw = stored as Record<string, unknown>;
	const restoreRaw = raw.restore as Record<string, unknown> | undefined;
	const restore = restoreRaw && isInt(restoreRaw.backupInterval) && isInt(restoreRaw.backupKeepFor)
		? { backupInterval: restoreRaw.backupInterval, backupKeepFor: restoreRaw.backupKeepFor }
		: undefined;

	return {
		enabled: typeof raw.enabled === "boolean" ? raw.enabled : DEFAULT_TIMELAPSE_CONFIG.enabled,
		intervalMinutes: isInt(raw.intervalMinutes) ? raw.intervalMinutes : DEFAULT_TIMELAPSE_CONFIG.intervalMinutes,
		...(restore ? { restore } : {}),
		...(typeof raw.appliedAt === "string" ? { appliedAt: raw.appliedAt } : {}),
		...(typeof raw.appliedBy === "string" ? { appliedBy: raw.appliedBy } : {}),
	};
}

/**
 * The `apply` command. `backupDir` comes from `TSHOCK_WD`, an env var, not the request, and the ctl
 * script refuses anything outside `[A-Za-z0-9/._-]` on its own side too; it is single-quoted here so
 * a hand-set env var with a space in it fails there rather than splitting into two arguments.
 */
export function buildTimelapseApplyCommand(enabled: boolean, backupDir: string): string[] {
	if (!/^\/[A-Za-z0-9/._-]+$/.test(backupDir)) {
		throw new Error(`TShock backup directory '${backupDir}' is not a plain absolute path`);
	}
	return [`${TIMELAPSE_CTL} apply --enabled=${enabled ? "true" : "false"} '--backup-dir=${backupDir}'`];
}

export function buildTimelapseStatusCommand(): string[] {
	return [`${TIMELAPSE_CTL} status`];
}

/** `<TSHOCK_WD>/tshock/backups`, which is where TShock's `SavePath` puts its `BackupManager`. */
export function tshockBackupDir(): string {
	const workingDir = (process.env.TSHOCK_WD || "").replace(/\/$/, "");
	if (!workingDir) {
		throw new Error("TShock working directory missing (TSHOCK_WD not set)");
	}
	return `${workingDir}/tshock/backups`;
}

/** Same reasoning as `isCollectorNotInstalled`: a missing script exits 127 before printing anything. */
export function isTimelapseNotInstalled(error: unknown): boolean {
	const message = (error as { message?: string } | null)?.message ?? "";
	return message.includes(`${TIMELAPSE_CTL}: not found`) || message.includes(`${TIMELAPSE_CTL}: No such file`);
}

/** Parses the last JSON line of `tte-timelapse-ctl` output; null when there isn't one. */
export function parseTimelapseStatus(result: SsmCommandResult): TimelapseStatus | null {
	const lines = (result.stdout || "")
		.split("\n")
		.map(line => line.trim())
		.filter(line => line.startsWith("{"));

	const last = lines[lines.length - 1];
	if (!last) return null;

	let parsed: Record<string, unknown>;
	try {
		parsed = JSON.parse(last) as Record<string, unknown>;
	} catch {
		return null;
	}

	if (typeof parsed.installed !== "boolean") return null;

	return {
		installed: parsed.installed,
		enabled: parsed.enabled === true,
		active: parsed.active === true,
		backupDir: typeof parsed.backupDir === "string" ? parsed.backupDir : "",
		backupDirExists: parsed.backupDirExists === true,
		pendingFrames: isInt(parsed.pendingFrames) ? parsed.pendingFrames : 0,
		lastUploadAt: isInt(parsed.lastUploadAt) ? parsed.lastUploadAt : 0,
		lastFrameAt: isInt(parsed.lastFrameAt) ? parsed.lastFrameAt : 0,
	};
}

// --- key layout ----------------------------------------------------------------------------------

/**
 * World names are percent-encoded with the inventory archive's player encoding. The box's
 * `encode_segment` (tte-timelapse-upload.sh) produces the same bytes, which is what lets
 * {@link worldPrefix} address a folder the box created. Change one, change both.
 */
export const encodeWorldSegment = encodePlayerSegment;
export const decodeWorldSegment = decodePlayerSegment;

export function instanceTimelapsePrefix(instanceId: string): string {
	return `${TIMELAPSE_PREFIX}/${instanceId}/`;
}

export function worldPrefix(instanceId: string, world: string): string {
	return `${instanceTimelapsePrefix(instanceId)}${encodeWorldSegment(world)}/`;
}

/** TShock's backup timestamp, `yyyy-MM-ddTHH.mm.ssZ`: fixed width, so it sorts as a string. */
const FRAME_TS = /^(\d{4}-\d{2}-\d{2})T(\d{2})\.(\d{2})\.(\d{2})Z$/;

/** Epoch seconds -> the frame timestamp format, for building `StartAfter` keys. */
export function formatFrameTimestamp(epochSec: number): string {
	return new Date(epochSec * 1000).toISOString().slice(0, 19).replace(/:/g, ".") + "Z";
}

export function frameTimestampToEpoch(ts: string): number | null {
	const match = FRAME_TS.exec(ts);
	if (!match) return null;
	const ms = Date.parse(`${match[1]}T${match[2]}:${match[3]}:${match[4]}Z`);
	return Number.isNaN(ms) ? null : Math.floor(ms / 1000);
}

export function isFrameTimestamp(value: unknown): value is string {
	return typeof value === "string" && frameTimestampToEpoch(value) !== null;
}

export type FrameRef = {
	/** Decoded world name, as the folder on the operator's disk will be named. */
	world: string,
	/** The raw (encoded) world segment, exactly as it is in S3. */
	worldSegment: string,
	/** `yyyy-MM-ddTHH.mm.ssZ`. */
	timestamp: string,
	capturedAt: number,
	/** `<timestamp>.wld`, the file name the frame downloads as. */
	fileName: string,
	key: string,
	size: number,
};

/** Reads a frame out of its key; null for anything else under the prefix. */
export function parseFrameKey(instanceId: string, key: string, size: number): FrameRef | null {
	const base = instanceTimelapsePrefix(instanceId);
	if (!key.startsWith(base)) return null;

	const parts = key.slice(base.length).split("/");
	if (parts.length !== 2) return null;

	const [worldSegment, fileName] = parts as [string, string];
	if (!worldSegment || !fileName.endsWith(".wld")) return null;

	const timestamp = fileName.slice(0, -".wld".length);
	const capturedAt = frameTimestampToEpoch(timestamp);
	if (capturedAt === null) return null;

	return {
		world: decodeWorldSegment(worldSegment),
		worldSegment,
		timestamp,
		capturedAt,
		fileName,
		key,
		size,
	};
}
