import { compile, obj, opt, str } from "@earendil-works/pi-schema";
import { execFile } from "node:child_process";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const ACTIVE_WINDOW_SCHEMA = obj({ address: opt(str({ minLength: 1 })) }, { open: true });
const isActiveWindow = compile(ACTIVE_WINDOW_SCHEMA).check;

async function hyprlandFocusCommand(): Promise<string | undefined> {
	try {
		const { stdout } = await execFileAsync("hyprctl", ["activewindow", "-j"]);
		const parsed = JSON.parse(stdout);

		if (!isActiveWindow(parsed) || !parsed.address) return undefined;

		// Hyprland 0.56 uses the Lua dispatcher API; the old
		// `focuswindow address:...` syntax is rejected.
		return `hyprctl dispatch "hl.dsp.focus({ window = 'address:${parsed.address}' })"`;
	} catch {
		return undefined;
	}
}

export async function resolveFocusCommand(
	setting: string,
	env: NodeJS.ProcessEnv = process.env,
): Promise<string | undefined> {
	const mode = setting.trim();

	if (!mode || mode === "none") return undefined;

	if (mode !== "auto") return mode;

	if (env.XDG_SESSION_DESKTOP === "Hyprland") return await hyprlandFocusCommand();

	return undefined;
}
