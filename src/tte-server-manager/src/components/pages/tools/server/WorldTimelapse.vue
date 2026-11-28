<template>
	<StatusTile
		:perm-required="[PERMISSIONS.server.timelapse.read, PERMISSIONS.server.timelapse.write]"
		match-any-permission
		collapsible
		:loading="loading.config || loading.save || loading.worlds || Boolean(generating)"
	>
		<template #header>
			<Icon icon="clock" color="text-gray-6" size="4" />
			<p class="text-gray-6 ml-2 text-lg">World Timelapse</p>
		</template>
		<template #summary>
			<p class="text-2xl text-teal-4">{{ summaryText }}</p>
		</template>
		<template #content>
			<div class="p-4">
				<!-- Always shown, and first: the one thing about this feature that loses data if missed. -->
				<div class="bg-gray-2 p-4 rounded-lg border border-yellow-2 mb-4">
					<p class="font-main font-bold text-yellow-2">
						Warning: frames are deleted {{ retentionDays }} days after they're captured.
						Be sure to download them before then.
					</p>
					<!-- <p class="font-main font-semibold text-gray-7 mt-1 max-w-3xl">
						Nothing here keeps them longer. For a timelapse that runs past a week, download the frames at
						least once a week; running the same download command again only fetches frames you don't have yet.
					</p> -->
				</div>

				<div v-if="!loaded">
					<p class="font-main font-semibold text-gray-7">{{ loadError || "Loading…" }}</p>
				</div>

				<template v-else>
					<p v-if="configured === false" class="font-main font-bold text-yellow-2 mb-4">
						Timelapse has never been set up on this server. The values below are defaults.
					</p>
					<p v-if="installed === false" class="font-main font-bold text-yellow-2 mb-4">
						The timelapse uploader isn't installed on this instance. Re-run setup.sh with
						<span class="font-mono">--only timelapse</span> to add it.
					</p>
					<p v-else-if="drift" class="font-main font-bold text-yellow-2 mb-4">
						The instance isn't running the saved setting. Save again to re-apply it.
					</p>
					<p v-if="!instanceOnline" class="font-main font-semibold text-gray-7 mb-4">
						Start the instance to change these settings. Frames already uploaded can still be downloaded below.
					</p>

					<div class="bg-gray-2 p-4 rounded-lg border border-gray-5">
						<div class="flex justify-between items-start">
							<div class="flex items-center gap-2">
								<Checkbox
									class="h-4 w-4"
									:value="form.enabled"
									:disabled="!canEdit"
									@input="toggleEnabled"
								/>
								<p :class="['font-main font-bold text-gray-8', { 'cursor-pointer': canEdit }]" @click="toggleEnabled">Capture frames</p>
							</div>
							<RefreshButton
								:variant="BTN_VARIANT.SECONDARY"
								:disabled="loading.config"
								@input="refresh"
							/>
						</div>
						<div class="flex justify-between flex-wrap gap-y-6">
							<div class="flex flex-col gap-y-2 mt-2">
								<p class="font-main font-bold text-gray-8">Minutes between frames ({{ INTERVAL_BOUNDS.min }}–{{ INTERVAL_BOUNDS.max }})</p>
								<ValueInput
									type="number"
									v-model="form.intervalMinutes"
									:disabled="!canEdit || !form.enabled"
									class="w-56"
								/>
							</div>
							<div class="flex gap-4">
								<FlexButton
									v-if="canEdit && hasChanges"
									:variant="BTN_VARIANT.DANGER"
									:disabled="loading.save"
									@input="resetForm"
									class="max-h-max self-end"
								>
									<p class="font-main font-bold py-2 px-8 md:px-12">DISCARD</p>
								</FlexButton>
								<FlexButton
									v-if="canEdit && (hasChanges || drift)"
									:variant="BTN_VARIANT.PRIMARY"
									:disabled="loading.save"
									@input="save"
									class="max-h-max self-end"
								>
									<p class="font-main font-bold py-2 px-8 md:px-12">SAVE</p>
								</FlexButton>
							</div>
						</div>
						<p class="font-main font-semibold text-gray-7 mt-4 max-w-3xl">
							Note that each frame is a full world copy (copied from standard TShock backup files).
							Each capture can cause a brief hitch, so be aware when setting short intervals. Captures
							are uploaded every few minutes. No captures are taken when nobody is online.
						</p>
					</div>

					<div v-if="actual && actual.installed" class="flex flex-wrap gap-x-8 gap-y-2 mt-4 font-main font-semibold text-gray-7">
						<p>Waiting to upload: <span class="text-teal-4">{{ actual.pendingFrames }}</span></p>
						<p>Newest frame: <span class="text-teal-4">{{ formatEpoch(actual.lastFrameAt) }}</span></p>
						<p>Last upload run: <span class="text-teal-4">{{ formatEpoch(actual.lastUploadAt) }}</span></p>
					</div>
				</template>

				<!-- Outside the config guard: frames are in S3 whether or not the box can be asked anything. -->
				<div class="mt-8">
					<div class="flex items-center justify-between gap-4">
						<p class="font-main font-bold text-gray-8">Uploaded frames</p>
						<RefreshButton
							:variant="BTN_VARIANT.SECONDARY"
							:disabled="loading.worlds"
							@input="fetchWorlds"
						/>
					</div>

					<p v-if="worldsError" class="font-main font-bold text-yellow-2 mt-2">{{ worldsError }}</p>
					<p v-else-if="worlds && worlds.length === 0" class="font-main font-semibold text-gray-7 mt-2">
						No frames have been uploaded for this server in the last {{ retentionDays }} days.
					</p>
					<p v-if="worldsTruncated" class="font-main font-bold text-yellow-2 mt-2">
						There were too many frames to count them all; the totals below are incomplete.
					</p>

					<div v-if="worlds && worlds.length" class="flex flex-col gap-2 mt-2">
						<div
							v-for="world in worlds"
							:key="world.world"
							class="bg-gray-2 p-4 rounded-lg border border-gray-5 flex flex-wrap items-center justify-between gap-4"
						>
							<div class="font-main">
								<p class="font-bold text-gray-8">{{ world.world }}</p>
								<p class="font-semibold text-gray-7 text-sm mt-1">
									{{ world.frameCount }} frame{{ plural(world.frameCount) }} · {{ formatFileSize(world.totalBytes) }}
									· {{ formatEpoch(world.firstAt) }} to {{ formatEpoch(world.lastAt) }}
								</p>
								<p class="font-semibold text-yellow-2 text-sm mt-1">
									Oldest frame is deleted around {{ formatEpoch(world.firstAt + retentionDays * 86400) }}
								</p>
							</div>
							<FlexButton
								:variant="BTN_VARIANT.PRIMARY"
								leftIcon="cloud-download"
								leftIconSize="4"
								:disabled="Boolean(generating)"
								@input="generateDownload(world)"
							>
								<div class="px-4 py-2">
									<span v-if="generating === world.world">SIGNING {{ generatedCount }}/{{ world.frameCount }}…</span>
									<span v-else>DOWNLOAD LIST</span>
								</div>
							</FlexButton>
						</div>
					</div>

					<!--
						Kept on screen after the file downloads: the command is what the person rendering needs, and
						alerts expire.
					-->
					<div v-if="lastDownload" class="mt-4 bg-gray-2 p-4 rounded-lg border border-gray-5 font-main">
						<p class="font-bold text-gray-8">
							Saved {{ lastDownload.fileName }} ({{ lastDownload.count }} frame{{ plural(lastDownload.count) }} of {{ lastDownload.world }})
						</p>
						<p class="font-semibold text-gray-7 mt-1">Run this in the folder the file was saved to:</p>
						<div class="flex items-stretch gap-2 mt-2">
							<code class="flex-1 bg-gray-1 text-teal-4 font-mono text-sm p-2 rounded border border-gray-5 break-all">{{ lastDownload.command }}</code>
							<FlexButton :variant="BTN_VARIANT.SECONDARY" @input="copyCommand">COPY</FlexButton>
						</div>
						<ul class="font-semibold text-gray-7 text-sm mt-3 list-disc pl-5 max-w-3xl">
							<li>Frames go into a <span class="font-mono">{{ lastDownload.folder }}</span> folder, named by the UTC time they were taken, so they sort in order.</li>
							<li>The links stop working within a few hours. If downloads start failing with 403, make a new list.</li>
							<li>On Windows PowerShell 5, type <span class="font-mono">curl.exe</span> instead of <span class="font-mono">curl</span>.</li>
							<li><span class="font-mono">--skip-existing</span> needs curl 8.10 or newer. On an older curl, leave it out; every frame is then downloaded again.</li>
						</ul>
					</div>
				</div>
			</div>
		</template>
	</StatusTile>
</template>

<script>
import RefreshButton from '@/components/common/RefreshButton.vue';
import Checkbox from '@/components/common/Checkbox.vue';
import ValueInput from '@/components/common/ValueInput.vue';
import { useServerStore } from '@/stores/serverStore';
import { get, put } from '@/util/api';
import { BTN_VARIANT } from '@/util/constants';
import { downloadText, slugForFilename } from '@/util/download';
import { formatFileSize, plural } from '@/util/format';
import { PERMISSIONS } from '@/util/permissionValues';

// Mirrors TIMELAPSE_INTERVAL_BOUNDS in _shared/shared/utils/tshock/WorldTimelapse.ts, which enforces it.
const INTERVAL_BOUNDS = { min: 2, max: 60 };

const DEFAULTS = { enabled: false, intervalMinutes: 5 };

// Overwritten by the API's `retentionDays`; this is only what shows before the first response.
const DEFAULT_RETENTION_DAYS = 7;

/** Quotes a value for a curl config file: double quotes, with backslash and quote escaped. */
const curlQuote = (value) => `"${String(value).replace(/\\/g, "\\\\").replace(/"/g, '\\"')}"`;

export default {
	components: {
		RefreshButton,
		Checkbox,
		ValueInput,
	},
	data() {
		return {
			PERMISSIONS,
			BTN_VARIANT,
			INTERVAL_BOUNDS,
			serverStore: useServerStore(),
			loaded: false,
			loadError: null,
			saved: { ...DEFAULTS },
			form: { ...DEFAULTS },
			configured: null,
			actual: null,
			installed: null,
			drift: false,
			retentionDays: DEFAULT_RETENTION_DAYS,
			worlds: null,
			worldsError: null,
			worldsTruncated: false,
			// World name while its link list is being built, else null. One at a time.
			generating: null,
			generatedCount: 0,
			lastDownload: null,
			loading: {
				config: false,
				save: false,
				worlds: false,
			},
		};
	},
	computed: {
		instanceId() {
			return this.serverStore.selectedInstanceID;
		},
		instanceOnline() {
			return Boolean(this.serverStore.selectedInstanceData?.online);
		},
		isShuttingDown() {
			return this.serverStore.isShuttingDown(this.instanceId);
		},
		canEdit() {
			return this.loaded
				&& this.instanceOnline
				&& !this.isShuttingDown
				&& this.installed !== false
				&& this.$checkPermissions(PERMISSIONS.server.timelapse.write);
		},
		hasChanges() {
			if (!this.loaded) return false;
			if (Boolean(this.form.enabled) !== Boolean(this.saved.enabled)) return true;
			return Number(this.form.intervalMinutes) !== Number(this.saved.intervalMinutes);
		},
		summaryText() {
			if (!this.loaded) return "Unknown";
			if (this.installed === false) return "Not installed";
			if (this.configured === false || !this.saved.enabled) return "Off";
			return `A frame every ${this.saved.intervalMinutes} min`;
		},
	},
	methods: {
		plural,
		formatFileSize,

		formatEpoch(epochSec) {
			if (!epochSec) return "never";
			return new Date(epochSec * 1000).toLocaleString([], {
				month: "short", day: "numeric", hour: "2-digit", minute: "2-digit",
			});
		},

		reset() {
			this.loaded = false;
			this.loadError = null;
			this.saved = { ...DEFAULTS };
			this.form = { ...DEFAULTS };
			this.configured = null;
			this.actual = null;
			this.installed = null;
			this.drift = false;
			this.worlds = null;
			this.worldsError = null;
			this.worldsTruncated = false;
			this.lastDownload = null;
		},

		resetForm() {
			this.form = { ...this.saved };
		},

		toggleEnabled() {
			if (this.canEdit) this.form.enabled = !this.form.enabled;
		},

		applyResponse(response) {
			if (!response || typeof response.config !== "object" || response.config === null) {
				throw new Error("The API returned an unexpected response");
			}

			this.saved = { ...response.config };
			this.resetForm();
			this.loaded = true;
			this.loadError = null;
			this.configured = response.configured === true;
			if (response.retentionDays) this.retentionDays = response.retentionDays;

			if (response.actual !== undefined) {
				this.actual = response.actual;
				this.drift = response.drift === true;
				if (response.actual) {
					this.installed = response.actual.installed;
				} else {
					this.installed = response.unreachable === "uploader-not-installed" ? false : null;
				}
			}
		},

		// The plain read is a Dynamo lookup; verify also asks the box, so it's only for an explicit refresh.
		async fetchConfig(verify = false) {
			if (!this.instanceId || this.loading.config) return;
			if (!this.$checkPermissions(PERMISSIONS.server.timelapse.read)) {
				this.loadError = "You don't have permission to read the timelapse settings.";
				return;
			}

			const requestedFor = this.instanceId;
			this.loading.config = true;
			try {
				const response = await get(
					`/server/${requestedFor}/timelapse/config${verify ? "?verify=true" : ""}`,
					PERMISSIONS.server.timelapse.read
				);
				if (requestedFor !== this.instanceId) return;
				this.applyResponse(response);
			} catch (e) {
				if (requestedFor !== this.instanceId) return;
				this.loaded = false;
				this.loadError = e.message || "Could not read the timelapse settings.";
				this.$alert.error("Error fetching timelapse settings");
				console.error(e);
			} finally {
				this.loading.config = false;
			}
		},

		refresh() {
			this.fetchConfig(this.instanceOnline);
		},

		async fetchWorlds() {
			if (!this.instanceId || this.loading.worlds) return;
			if (!this.$checkPermissions(PERMISSIONS.server.timelapse.read)) return;

			const requestedFor = this.instanceId;
			this.loading.worlds = true;
			this.worldsError = null;
			try {
				const response = await get(`/server/${requestedFor}/timelapse/worlds`, PERMISSIONS.server.timelapse.read);
				if (requestedFor !== this.instanceId) return;
				if (!response || !Array.isArray(response.worlds)) {
					throw new Error("The API returned an unexpected response");
				}
				this.worlds = response.worlds;
				this.worldsTruncated = response.truncated === true;
				if (response.retentionDays) this.retentionDays = response.retentionDays;
			} catch (e) {
				if (requestedFor !== this.instanceId) return;
				this.worlds = null;
				this.worldsError = e.message || "Could not list the uploaded frames.";
				console.error(e);
			} finally {
				this.loading.worlds = false;
			}
		},

		async save() {
			this.$validatePermissions(PERMISSIONS.server.timelapse.write);
			if (!this.canEdit || this.loading.save) return;

			const interval = Number(this.form.intervalMinutes);
			if (!Number.isInteger(interval) || interval < INTERVAL_BOUNDS.min || interval > INTERVAL_BOUNDS.max) {
				this.$alert.error(`Minutes between frames must be a whole number from ${INTERVAL_BOUNDS.min} to ${INTERVAL_BOUNDS.max}`);
				return;
			}

			this.loading.save = true;
			try {
				const response = await put(
					`/server/${this.instanceId}/timelapse/config`,
					PERMISSIONS.server.timelapse.write,
					{ enabled: Boolean(this.form.enabled), intervalMinutes: interval }
				);
				this.applyResponse(response);
				this.drift = false;
				this.$alert.success(response.config.enabled ? "Timelapse capture is on" : "Timelapse capture is off");
				if (response.reloadError) {
					this.$alert.warning("Saved, but TShock didn't reload its config. The new interval applies at the next launch.");
				}
			} catch (e) {
				if (e.code === "UPLOADER_NOT_INSTALLED") this.installed = false;
				if (e.code === "APPLY_STILL_RUNNING") {
					this.$alert.warning(e.message);
				} else {
					this.$alert.error(e.message || "Error saving timelapse settings");
				}
				console.error(e);
			} finally {
				this.loading.save = false;
			}
		},

		/**
		 * Signs every frame of one world, a page at a time, and saves the links as a curl config file. The
		 * file is the hand-off: whoever renders runs one curl command against it, with nothing to sign in to.
		 */
		async generateDownload(world) {
			this.$validatePermissions(PERMISSIONS.server.timelapse.read);
			if (this.generating) return;

			const instanceId = this.instanceId;
			this.generating = world.world;
			this.generatedCount = 0;

			try {
				const frames = [];
				let after = null;
				do {
					const params = new URLSearchParams({ world: world.world });
					if (after) params.set("after", after);
					const page = await get(`/server/${instanceId}/timelapse/download?${params}`, PERMISSIONS.server.timelapse.read);
					if (!page || !Array.isArray(page.frames)) {
						throw new Error("The API returned an unexpected response");
					}
					frames.push(...page.frames);
					this.generatedCount = frames.length;
					after = page.next;
				} while (after);

				if (frames.length === 0) {
					this.$alert.warning(`No frames are left for ${world.world}. They may have just expired.`);
					return;
				}

				const instanceName = this.serverStore.instances.find(i => i.id === instanceId)?.name || instanceId;
				const folder = slugForFilename(world.world);
				const fileName = `${folder}-timelapse.curl`;
				const command = `curl --parallel --create-dirs --skip-existing --fail --retry 3 -K "${fileName}"`;
				const first = frames[0];
				const last = frames[frames.length - 1];

				const lines = [
					`# World timelapse frames: ${world.world} (${instanceName})`,
					`# ${frames.length} frames, ${new Date(first.capturedAt * 1000).toISOString()} to ${new Date(last.capturedAt * 1000).toISOString()}`,
					`# Generated ${new Date().toISOString()}. The links stop working within a few hours.`,
					`# Run from this folder:`,
					`#   ${command}`,
					``,
				];
				for (const frame of frames) {
					lines.push(`url = ${curlQuote(frame.url)}`);
					lines.push(`output = ${curlQuote(`${folder}/${frame.fileName}`)}`);
				}

				downloadText(fileName, lines.join("\n") + "\n");

				this.lastDownload = {
					world: world.world,
					fileName,
					folder,
					command,
					count: frames.length,
				};
			} catch (e) {
				this.$alert.error(e.message || "Error building the download list");
				console.error(e);
			} finally {
				this.generating = null;
			}
		},

		async copyCommand() {
			try {
				await navigator.clipboard.writeText(this.lastDownload.command);
				this.$alert.success("Command copied");
			} catch (e) {
				this.$alert.warning("Couldn't copy automatically; select the command and copy it by hand.");
				console.error(e);
			}
		},

		load() {
			if (!this.instanceId || !this.$checkPermissions(PERMISSIONS.server.timelapse.read)) {
				if (this.instanceId) this.loadError = "You don't have permission to read the timelapse settings.";
				return;
			}
			this.fetchConfig(false);
			this.fetchWorlds();
		},
	},
	watch: {
		instanceId(value, previous) {
			if (value === previous) return;
			this.reset();
			this.load();
		},
	},
	mounted() {
		this.load();
	},
};
</script>
