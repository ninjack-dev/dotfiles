/**
 * Pi Notify Extension
 *
 * Sends a native terminal notification when Pi finishes a run and is waiting
 * for input. The extension stays quiet by default. Press the configured
 * shortcut (default `alt+n`) to arm a one-shot notification for the next
 * settle. A persistent on/off glyph is rendered in the footer, which wraps
 * the built-in FooterComponent so its stats and layout are preserved.
 *
 * Config lives in ~/.pi/agent/extra-settings.json under `notify`:
 *
 *   {
 *     "notify": {
 *       "shortcut": "alt+n",
 *       "title": "Pi - {session}",
 *       "body": "Ready for input - {prompt}",
 *       "icon": "pi-coding-agent",
 *       "backend": "auto",
 *       "focusCommand": "auto",
 *       "promptMaxLength": 100,
 *       "indicatorOn": "\uf0f3",
 *       "indicatorOff": "\uf1f6"
 *     }
 *   }
 *
 * Templates expand `{session}` (session name or directory), `{dir}`, `{cwd}`,
 * `{prompt}` (first user message, whitespace-collapsed and truncated to
 * `promptMaxLength`, 0 = unlimited), and `{id}` (first 8 session id chars).
 * Unknown placeholders stay as-is.
 *
 * `backend` selects the notifier: `auto` (default), `osc777`, `osc99`, `toast`,
 * or `notify-send`. Auto picks in priority order, starting with OSC 99 after
 * probing the terminal at session start. Unrecognized terminals use
 * `notify-send` when available, otherwise a best-effort OSC 777.
 *
 * Every notifier receives the same Notification (title, body, appName, icon,
 * actions). `focusCommand` adds a clickable Focus action to `notify-send`
 * notifications; `auto` selects a desktop focus provider, empty or `none`
 * disables it, and anything else is a shell command. An action keeps a
 * `notify-send` notification alive until clicked or closed. `indicatorOn` /
 * `indicatorOff` accept any string; empty `indicatorOff` hides it while
 * disarmed.
 */

import {
	FooterComponent,
	getAgentDir,
	type ExtensionAPI,
	type ExtensionContext,
} from "@earendil-works/pi-coding-agent";
import { compile, num, obj, oneOf, opt, str } from "@earendil-works/pi-schema";
import { type KeyId, truncateToWidth, visibleWidth } from "@earendil-works/pi-tui";
import { spawn } from "node:child_process";
import { accessSync, constants, readFileSync } from "node:fs";
import { basename, delimiter, join } from "node:path";
import { resolveFocusCommand } from "./notify/window-focus.ts";

interface NotificationAction {
	id: string;
	label: string;
	/** Called when a notifier reports this action as invoked. */
	run?: () => void;
}

interface Notification {
	title: string;
	body: string;
	/** Application name, used for grouping and as an icon fallback. */
	appName: string;
	/** Optional notifier-specific icon name or path. */
	icon?: string;
	/** Clickable buttons. Ignored by notifiers without action support. */
	actions?: NotificationAction[];
}

interface Notifier {
	/** Calls `notification.actions` callbacks when the user activates them. */
	readonly supportsActions?: boolean;
	send(notification: Notification): void;
}

/**
 * Run a command detached from Pi. Notifications are best-effort: a missing or
 * broken command must never interrupt the agent, so errors are swallowed.
 */
function spawnDetached(command: string, args: string[]): void {
	const child = spawn(command, args, { detached: true, stdio: "ignore" });
	child.on("error", () => {});
	child.unref();
}

/** OSC 777 payloads are semicolon-separated and BEL-terminated. */
function osc777Text(text: string): string {
	return text
		.replace(/[\u0000-\u001f\u007f-\u009f]/g, " ")
		.replace(/;/g, ",")
		.replace(/\s+/g, " ")
		.trim();
}

function base64(text: string): string {
	return Buffer.from(text, "utf8").toString("base64");
}

/** Escape Pango markup in plain notification text. */
function escapeMarkup(text: string): string {
	return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

function escapePowershell(text: string): string {
	return text.replace(/'/g, "''");
}

function windowsToastScript({ title, body, appName }: Notification): string {
	const type = "Windows.UI.Notifications";
	const mgr = `[${type}.ToastNotificationManager, ${type}, ContentType = WindowsRuntime]`;
	const template = `[${type}.ToastTemplateType]::ToastText02`;
	const toast = `[${type}.ToastNotification]::new($xml)`;

	return [
		`${mgr} > $null`,
		`$xml = [${type}.ToastNotificationManager]::GetTemplateContent(${template})`,
		`$texts = $xml.GetElementsByTagName('text')`,
		`$texts[0].AppendChild($xml.CreateTextNode('${escapePowershell(title)}')) > $null`,
		`$texts[1].AppendChild($xml.CreateTextNode('${escapePowershell(body)}')) > $null`,
		`[${type}.ToastNotificationManager]::CreateToastNotifier('${escapePowershell(appName)}').Show(${toast})`,
	].join("; ");
}

// Stable per-process id so repeat notifications replace each other instead of
// stacking up.
const OSC99_ID = `pi-${process.pid}`;
const OSC99_QUERY_ID = `pi-query-${process.pid}`;
const OSC99_QUERY_SEQUENCE = `\x1b]99;i=${OSC99_QUERY_ID}:p=?;\x1b\\\x1b[c`;
const OSC99_QUERY_TIMEOUT_MS = 300;
const DEVICE_ATTRIBUTES_REPLY = /^\x1b\[\?[\d;]*c$/;

function isOsc99QueryReply(data: string): boolean {
	if (!data.startsWith("\x1b]99;")) return false;
	const metadata = (data.slice(5).split(";")[0] ?? "").replace(/\s+/g, "");

	return metadata.includes(`i=${OSC99_QUERY_ID}`) && metadata.includes("p=?");
}

/**
 * Ask the terminal for OSC 99 support and terminate the query with a primary
 * device attributes request. Replies arrive through the TUI input stream, so
 * consume both the capability reply and the DA1 sentinel before returning.
 */
function queryOsc99Support(ctx: ExtensionContext): Promise<boolean | undefined> {
	if (ctx.mode !== "tui" || !process.stdout.isTTY) return Promise.resolve(undefined);

	return new Promise((resolve) => {
		let supported = false;
		let unsubscribe: (() => void) | undefined;

		const finish = (result: boolean | undefined): void => {
			clearTimeout(timer);
			unsubscribe?.();
			resolve(result);
		};

		const timer = setTimeout(() => finish(supported || undefined), OSC99_QUERY_TIMEOUT_MS);
		unsubscribe = ctx.ui.onTerminalInput((data) => {
			if (isOsc99QueryReply(data)) {
				supported = true;

				return { consume: true };
			}

			if (DEVICE_ATTRIBUTES_REPLY.test(data)) {
				finish(supported);

				return { consume: true };
			}

			return undefined;
		});
		process.stdout.write(OSC99_QUERY_SEQUENCE);
	});
}

const NOTIFIER_NAMES = ["auto", "osc99", "osc777", "toast", "notify-send"] as const;

type NotifierName = (typeof NOTIFIER_NAMES)[number];

const NOTIFIERS = {
	osc99: {
		send(notification) {
			// Kitty OSC 99: i=notification id, d=0 means not done yet, p=body for
			// the second part. `n` is a base64 icon name resolved from the XDG
			// icon theme, `f` is the base64 application name. Payloads are base64
			// encoded (e=1) so arbitrary text survives the escape sequence intact.
			// The title is sent first with d=0 so kitty holds the notification
			// until the body arrives.
			const metadata = [`i=${OSC99_ID}`, "d=0", "e=1", `f=${base64(notification.appName)}`];

			if (notification.icon) {
				metadata.push(`n=${base64(notification.icon)}`);
			}

			process.stdout.write(
				`\x1b]99;${metadata.join(":")};${base64(escapeMarkup(notification.title))}\x1b\\`,
			);
			process.stdout.write(
				`\x1b]99;i=${OSC99_ID}:p=body:e=1;${base64(escapeMarkup(notification.body))}\x1b\\`,
			);
		},
	},
	toast: {
		send(notification) {
			spawnDetached("powershell.exe", [
				"-NoProfile",
				"-Command",
				windowsToastScript(notification),
			]);
		},
	},
	osc777: {
		send(notification) {
			const title = osc777Text(notification.title);
			const body = osc777Text(notification.body);
			process.stdout.write(`\x1b]777;notify;${title};${body}\x07`);
		},
	},
	"notify-send": {
		supportsActions: true,
		send(notification) {
			const actions = notification.actions ?? [];
			const args = ["--app-name", notification.appName];

			if (notification.icon) args.push("--icon", notification.icon);

			for (const action of actions) {
				args.push("--action", `${action.id}=${action.label}`);
			}

			args.push(escapeMarkup(notification.title));

			if (notification.body.length > 0) args.push(escapeMarkup(notification.body));

			if (actions.length === 0) {
				spawnDetached("notify-send", args);

				return;
			}

			// `--action` implies `--wait`: notify-send prints the invoked action id
			// to stdout when it is activated, then exits. Read it back and run the
			// matching callback.
			try {
				const child = spawn("notify-send", args, { stdio: ["ignore", "pipe", "ignore"] });
				let buffer = "";
				child.stdout?.setEncoding("utf8");
				child.stdout?.on("data", (chunk: string) => {
					const lines = (buffer + chunk).split("\n");
					buffer = lines.pop() ?? "";

					for (const id of lines) {
						actions.find((action) => action.id === id.trim())?.run?.();
					}
				});
				child.on("error", () => {});
				// Do not let an unclicked notification keep Pi alive on exit.
				child.unref();
				// SAFETY: Node stdout pipes are net.Socket instances, which expose unref().
				(child.stdout as { unref?(): void } | null)?.unref?.();
			} catch {
				// Ignore.
			}
		},
	},
} satisfies Record<Exclude<NotifierName, "auto">, Notifier>;

const DEFAULT_SETTINGS = {
	// SAFETY: registerShortcut accepts any KeyId and ignores unknown bindings.
	shortcut: "alt+n" as KeyId,
	title: "Pi - {session}",
	body: "Ready for input - {prompt}",
	icon: "pi-coding-agent",
	// SAFETY: NotifierName is the closed union of configured notifier ids.
	notifier: "auto" as NotifierName,
	promptMaxLength: 100,
	focusCommand: "auto",
	// Nerd Font glyphs present in JetBrainsMono Nerd Font:
	// nf-fa-bell / nf-fa-bell-slash.
	indicatorOn: "\uf0f3",
	indicatorOff: "\uf1f6",
};

type NotifySettings = typeof DEFAULT_SETTINGS;

const SETTINGS_SCHEMA = obj({
	notify: opt(
		obj(
			{
				shortcut: opt(str()),
				title: opt(str()),
				body: opt(str()),
				icon: opt(str()),
				backend: opt(oneOf(NOTIFIER_NAMES)),
				promptMaxLength: opt(num()),
				focusCommand: opt(str()),
				indicatorOn: opt(str()),
				indicatorOff: opt(str()),
			},
			{ open: true },
		),
	),
}, { open: true });

const isSettingsFile = compile(SETTINGS_SCHEMA).check;

function readSettings(): NotifySettings {
	const settings: NotifySettings = { ...DEFAULT_SETTINGS };

	try {
		const parsed = JSON.parse(readFileSync(join(getAgentDir(), "extra-settings.json"), "utf8"));

		if (!isSettingsFile(parsed) || !parsed.notify) return settings;
		const raw = parsed.notify;
		const shortcut = raw.shortcut?.trim();

		if (shortcut) {
			// SAFETY: User-supplied key id; registerShortcut accepts any KeyId and ignores unknown bindings.
			settings.shortcut = shortcut as KeyId;
		}

		settings.title = raw.title || settings.title;
		settings.body = raw.body || settings.body;
		settings.icon = raw.icon?.trim() ?? settings.icon;
		settings.notifier = raw.backend ?? settings.notifier;

		if (raw.promptMaxLength !== undefined && Number.isFinite(raw.promptMaxLength)) {
			settings.promptMaxLength = Math.max(0, Math.floor(raw.promptMaxLength));
		}

		settings.focusCommand = raw.focusCommand?.trim() ?? settings.focusCommand;
		settings.indicatorOn = raw.indicatorOn ?? settings.indicatorOn;
		settings.indicatorOff = raw.indicatorOff ?? settings.indicatorOff;
	} catch {
		// Missing or invalid settings file; keep defaults.
	}

	return settings;
}

function truncate(text: string, maxLength: number): string {
	if (maxLength <= 0 || text.length <= maxLength) return text;

	return `${text.slice(0, Math.max(0, maxLength - 1)).trimEnd()}…`;
}

/** First user message in the session, matching SessionInfo.firstMessage in /resume. */
function firstUserPrompt(ctx: ExtensionContext): string | undefined {
	for (const entry of ctx.sessionManager.getEntries()) {
		if (entry.type !== "message" || entry.message.role !== "user") continue;
		const { content } = entry.message;

		const parts = Array.isArray(content)
			? content.flatMap((part) => (part.type === "text" ? [part.text] : []))
			: [content];

		const text = parts.join(" ").replace(/\s+/g, " ").trim();

		if (text.length > 0) return text;
	}

	return undefined;
}

function renderTemplate(template: string, values: Record<string, string>): string {
	return template.replace(/\{(\w+)\}/g, (_, key: string) => values[key] ?? `{${key}}`);
}

function findCommand(name: string): string | undefined {
	for (const directory of process.env.PATH?.split(delimiter) ?? []) {
		if (!directory) continue;

		const command = join(directory, name);

		try {
			accessSync(command, constants.X_OK);

			return command;
		} catch {
			// Not executable in this directory.
		}
	}

	return undefined;
}

/** Terminals known to render OSC 777 `notify` sequences natively. */
function isOsc777Terminal(env: NodeJS.ProcessEnv): boolean {
	const term = env.TERM ?? "";
	const program = env.TERM_PROGRAM ?? "";

	return Boolean(
		env.WEZTERM_PANE || env.WEZTERM_EXECUTABLE || program === "WezTerm" ||
			env.ITERM_SESSION_ID || program === "iTerm.app" ||
			env.GHOSTTY_RESOURCES_DIR || program === "ghostty" || term.includes("ghostty") ||
			term.startsWith("rxvt-unicode"),
	);
}

function selectNotifier(notifier: NotifierName, osc99Support?: boolean): Notifier {
	if (notifier !== "auto") return NOTIFIERS[notifier];
	const env = process.env;
	const isTerminal = Boolean(process.stdout.isTTY);

	if (isTerminal && osc99Support === true) return NOTIFIERS.osc99;

	if (findCommand("powershell.exe") && (process.platform === "win32" || (isTerminal && Boolean(env.WT_SESSION)))) {
		return NOTIFIERS.toast;
	}

	const hasNotifySend = findCommand("notify-send") !== undefined;

	if (isTerminal && (isOsc777Terminal(env) || !hasNotifySend)) return NOTIFIERS.osc777;

	return hasNotifySend ? NOTIFIERS["notify-send"] : { send() {} };
}

export default function (pi: ExtensionAPI) {
	const settings = readSettings();
	let armed = false;
	let osc99Support: boolean | undefined;
	let osc99Queried = false;
	let refreshFooter: (() => void) | undefined;
	let focusCommand: Promise<string | undefined> | undefined;

	const installFooter = (ctx: ExtensionContext): void => {
		if (!ctx.hasUI) return;

		// Minimal AgentSession stand-in for the built-in FooterComponent. It only
		// reads state (model/thinking), sessionManager, getContextUsage(), and
		// modelRuntime.isUsingSubscription(); everything else is self-contained.
		const sessionLike = {
			get state() {
				return { model: ctx.model, thinkingLevel: ctx.thinkingLevel };
			},
			sessionManager: ctx.sessionManager,
			getContextUsage: () => ctx.getContextUsage(),
			modelRuntime: {
				isUsingSubscription: (providerId: string) => {
					if (providerId === "kimi-coding") return true;
					const model = ctx.model;

					if (!model || model.provider !== providerId) return false;

					return (
						ctx.modelRegistry.isUsingOAuth(model) &&
						ctx.modelRegistry.getProvider(providerId)?.auth.oauth?.isSubscription === true
					);
				},
			},
		};

		ctx.ui.setFooter((tui, theme, footerData) => {
			// SAFETY: FooterComponent only reads the subset of AgentSession fields provided above.
			const base = new FooterComponent(
				sessionLike as ConstructorParameters<typeof FooterComponent>[0],
				footerData,
			);

			const unsubscribe = footerData.onBranchChange(() => tui.requestRender());
			refreshFooter = () => tui.requestRender();

			return {
				dispose() {
					unsubscribe();
					base.dispose();
					refreshFooter = undefined;
				},
				invalidate: () => base.invalidate(),
				render(width: number): string[] {
					const glyph = armed ? settings.indicatorOn : settings.indicatorOff;

					if (glyph.length === 0) {
						return base.render(width);
					}

					const colored = theme.fg(armed ? "accent" : "dim", glyph);
					const glyphWidth = visibleWidth(glyph);
					// Render the built-in footer narrower so the indicator never
					// overlaps the model name, then right-align the indicator on the
					// last line.
					const lines = base.render(Math.max(1, width - glyphWidth - 1));

					if (lines.length === 0) {
						return [truncateToWidth(colored, width)];
					}

					const lastIndex = lines.length - 1;
					const last = lines[lastIndex] ?? "";
					const pad = Math.max(1, width - visibleWidth(last) - glyphWidth);
					lines[lastIndex] = truncateToWidth(last + " ".repeat(pad) + colored, width);

					return lines;
				},
			};
		});
	};

	pi.on("session_start", async (_event, ctx) => {
		installFooter(ctx);

		if (settings.notifier !== "auto" || osc99Queried) return;
		osc99Queried = true;
		osc99Support = await queryOsc99Support(ctx);
	});

	pi.registerShortcut(settings.shortcut, {
		description: "Toggle notify when the next agent turn completes",
		handler: (ctx) => {
			armed = !armed;

			if (armed) {
				focusCommand = selectNotifier(settings.notifier, osc99Support).supportsActions
					? resolveFocusCommand(settings.focusCommand)
					: undefined;
			} else {
				focusCommand = undefined;
			}

			refreshFooter?.();
			ctx.ui.notify(
				armed ? "Armed: will notify when the next turn completes." : "Disarmed: no notification.",
				"info",
			);
		},
	});

	// `agent_end` fires after each low-level run; Pi may still retry, compact,
	// or continue with queued follow-ups. Notify only after the full run settles.
	pi.on("agent_settled", async (_event, ctx) => {
		if (!armed) return;
		armed = false;
		refreshFooter?.();

		const cwd = ctx.sessionManager.getCwd() || ctx.cwd;
		const dir = basename(cwd) || cwd;
		const prompt = firstUserPrompt(ctx);

		const values = {
			dir,
			cwd,
			session: ctx.sessionManager.getSessionName() || dir,
			prompt: prompt ? truncate(prompt, settings.promptMaxLength) : "",
			id: ctx.sessionManager.getSessionId().slice(0, 8),
		};

		const pendingFocus = focusCommand;
		focusCommand = undefined;
		const focus = pendingFocus ? await pendingFocus : undefined;

		const notification: Notification = {
			title: renderTemplate(settings.title, values),
			body: renderTemplate(settings.body, values),
			appName: "Pi",
			icon: settings.icon || undefined,
			actions: focus
				? [{ id: "focus", label: "Focus", run: () => spawnDetached("sh", ["-c", focus]) }]
				: undefined,
		};

		selectNotifier(settings.notifier, osc99Support).send(notification);
	});
}
