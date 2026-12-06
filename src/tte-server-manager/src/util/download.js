/**
 * Triggers a browser download of `data` as pretty-printed JSON.
 *
 * `URL.revokeObjectURL` is deferred a tick rather than called synchronously after `click()` — some
 * browsers start the download asynchronously, and revoking immediately can race it.
 */
export function downloadJson(filename, data) {
	downloadText(filename, JSON.stringify(data, null, 2), "application/json");
}

/** Triggers a browser download of `text` as a file. */
export function downloadText(filename, text, type = "text/plain") {
	const blob = new Blob([text], { type });
	const url = URL.createObjectURL(blob);

	const link = document.createElement("a");
	link.href = url;
	link.download = filename;
	document.body.appendChild(link);
	link.click();
	link.remove();

	setTimeout(() => URL.revokeObjectURL(url), 0);
}

/** A filesystem-safe filename from free text — strips anything but the characters most filesystems allow. */
export function slugForFilename(text) {
	return String(text ?? "").trim().replace(/[^A-Za-z0-9._-]+/g, "-").replace(/^-+|-+$/g, "") || "server";
}
