import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { registerEditTool } from "./src/edit";
import { registerGrepTool } from "./src/grep";
import { registerReadTool } from "./src/read";
import { getGrepEnabled, getConfigWarnings } from "./src/config";
import { p5BoundaryRequired } from "../shared/expertise-mutation-boundary";

export default function (pi: ExtensionAPI): void {
	// pi_config patch #4 — off-switch (see PATCH_MANIFEST.json): setting
	// PI_HASHLINE_EDIT=0 (or "false") leaves core read/edit/grep untouched.
	const enabled = process.env.PI_HASHLINE_EDIT;
	const disabled = enabled === "0" || enabled === "false";
	if (disabled && !p5BoundaryRequired()) {
		return;
	}
	if (disabled) {
		registerEditTool(pi);
		return;
	}
	registerReadTool(pi);
	registerEditTool(pi);
	if (getGrepEnabled()) {
		registerGrepTool(pi);
	}

	pi.on("session_start", async (_event, ctx) => {
		const warnings = getConfigWarnings();
		if (warnings.length > 0) {
			ctx.ui.notify(
				`hashline.json config warnings:\n${warnings.join("\n")}`,
				"warning",
			);
		}

		const debugValue = process.env.PI_HASHLINE_DEBUG;
		if (debugValue === "1" || debugValue === "true") {
			ctx.ui.notify("Hashline Edit mode active", "info");
		}
	});
}
