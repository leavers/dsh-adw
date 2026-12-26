/*!
 * Upstream shortcut protocol validation and persistence (dsh-client-shortcuts).
 * MIT License, Copyright (c) 2026 DeepSeek.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */
/** Narrow unreachable switch arms (adapted from DeepSeek MIT license). */
function assertNever(value, context) { throw new Error(`Unexpected shortcut value${context ? `: ${context}` : ''}: ${String(value)}`); }
/** Return a fresh RFC 9562 v4 UUID via getRandomValues (works on plain HTTP origins). */
function randomUUID() {
	const bytes = globalThis.crypto.getRandomValues(new Uint8Array(16));
	const hex = Array.from(bytes, (byte, index) => {
		const pinned = index === 6 ? (byte & 0x0f) | 0x40 : index === 8 ? (byte & 0x3f) | 0x80 : byte;
		return pinned.toString(16).padStart(2, "0");
	}).join("");
	return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}
//#region lib/types/binding.js
const keyNames = {
	Slash: "/",
	Comma: ",",
	Period: ".",
	Backslash: "\\",
	Backquote: "`",
	Minus: "-",
	Equal: "=",
	BracketLeft: "[",
	BracketRight: "]",
	Semicolon: ";",
	Quote: "'",
	Enter: "Enter",
	Escape: "Esc",
	Space: "Space",
	Tab: "Tab",
	Backspace: "Backspace",
	Delete: "Delete",
	ArrowUp: "↑",
	ArrowDown: "↓",
	ArrowLeft: "←",
	ArrowRight: "→"
};
const modifierOrder = [
	"control",
	"alt",
	"shift",
	"meta"
];
/**
* Expand logical modifiers, deduplicate, and validate the physical code.
* @param binding - declared binding.
* @param platform - receiving device platform.
* @returns canonical binding; unsupported codes throw during registration.
*/
function normalizeBinding(binding, platform) {
	const codes = [binding.code, ...binding.secondCode === void 0 ? [] : [binding.secondCode]];
	codes.sort();
	for (const code of codes) if (!/^(Key[A-Z]|Digit[0-9]|F([1-9]|1[0-9]|2[0-4]))$/u.test(code) && !Object.hasOwn(keyNames, code)) throw new Error(`Unsupported shortcut code: ${code}`);
	if (codes.length === 2 && codes[0] === codes[1]) throw new Error("Shortcut keys must be distinct");
	const modifiers = new Set(binding.modifiers.map((value) => value === "primary" ? platform === "macos" ? "meta" : "control" : value));
	return {
		code: codes[0],
		...codes[1] === void 0 ? {} : { secondCode: codes[1] },
		modifiers: modifierOrder.filter((value) => modifiers.has(value))
	};
}
/**
* Produce an exact-match index from a normalized binding.
* @param binding - normalized physical key and modifiers.
* @returns stable index used for both matching and conflict checks.
*/
function bindingKey(binding) {
	const codes = binding.secondCode === void 0 ? [binding.code] : [binding.code, binding.secondCode].sort();
	return [...binding.modifiers, ...codes].join("+");
}
/**
* Check Web combinations: Windows and macOS also admit any three or four modifiers; Linux retains the limited set.
* @param binding - normalized candidate.
* @param platform - receiving device platform.
* @returns whether this combination is admitted; admission does not guarantee browser or system delivery.
*/
function isWebBindingAllowed(binding, platform) {
	if (binding.secondCode !== void 0) return false;
	if (platform === "windows" || platform === "macos") {
		if (binding.modifiers.length >= 3) return true;
		const primary = platform === "macos" ? "meta" : "control";
		if (binding.modifiers.length === 1 && (["Comma", "Backslash"].includes(binding.code) && binding.modifiers[0] === primary || binding.code === "Backquote" && binding.modifiers[0] === "control")) return true;
		if (binding.modifiers.length === 2 && binding.modifiers.includes(primary) && (binding.modifiers.includes("alt") || binding.modifiers.includes("shift"))) return true;
	}
	return [
		{
			code: "Slash",
			modifiers: ["primary"]
		},
		{
			code: "Comma",
			modifiers: ["primary", "shift"]
		},
		{
			code: "Period",
			modifiers: ["primary", "shift"]
		}
	].some((candidate) => bindingKey(binding) === bindingKey(normalizeBinding(candidate, platform)));
}
//#endregion
//#region lib/types/configuration.js
/** Validated preference documents and deterministic conflict resolution, without browser dependencies. */
const record = (value) => typeof value === "object" && value !== null && !Array.isArray(value);
const commandPattern = /^[a-z][a-zA-Z0-9-]*(?:\.[a-zA-Z][a-zA-Z0-9-]*)+$/u;
/**
* Validate JSON binding fields before normalization; unknown fields are rejected to prevent lossy rewrites.
* @param value - file or IPC input.
* @returns a binding with a supported physical code, or null for explicit removal.
*/
function parseBinding(value) {
	if (value === null) return null;
	if (!record(value) || Object.keys(value).some((key) => key !== "code" && key !== "secondCode" && key !== "modifiers") || typeof value.code !== "string" || !Array.isArray(value.modifiers) || Object.hasOwn(value, "secondCode") && typeof value.secondCode !== "string" || !value.modifiers.every((modifier) => typeof modifier === "string" && [
		"primary",
		"control",
		"alt",
		"shift",
		"meta"
	].includes(modifier))) throw new Error("Invalid shortcut binding");
	const binding = {
		code: value.code,
		modifiers: value.modifiers,
		...typeof value.secondCode === "string" ? { secondCode: value.secondCode } : {}
	};
	normalizeBinding(binding, "windows");
	return binding;
}
/** Match one declared profile's override object entries. */
function parseProfileOverrides(overrides, schemaVersion) {
	const bindings = {};
	for (const [id, binding] of Object.entries(overrides)) {
		if (!commandPattern.test(id)) return null;
		const parsed = parseBinding(binding);
		if (schemaVersion === 1 && parsed?.secondCode !== void 0) return null;
		bindings[id] = parsed;
	}
	return bindings;
}
/** Match every declared profile's override table or return null. */
function parseProfiles(profiles, schemaVersion) {
	const result = {};
	for (const [profile, overrides] of Object.entries(profiles)) {
		if (!/^(desktop|web):(macos|windows|linux)$/u.test(profile) || !record(overrides)) return null;
		const bindings = parseProfileOverrides(overrides, schemaVersion);
		if (bindings === null) return null;
		result[profile] = bindings;
	}
	return result;
}
/**
* Decode the complete document while preserving dormant command overrides.
* @param raw - stored JSON, or null for a missing document.
* @returns the accepted document or a classified read failure.
*/
function parseShortcutDocument(raw) {
	if (raw === null) return { schemaVersion: 1, profiles: {} };
	try {
		const value = JSON.parse(raw);
		if (!record(value)) return "invalid";
		if (typeof value.schemaVersion === "number" && value.schemaVersion > 2) return "future";
		if (value.schemaVersion !== 1 && value.schemaVersion !== 2 || !record(value.profiles) || Object.keys(value).some((key) => key !== "schemaVersion" && key !== "profiles")) return "invalid";
		const profiles = parseProfiles(value.profiles, value.schemaVersion);
		return profiles === null ? "invalid" : { schemaVersion: value.schemaVersion, profiles };
	} catch (_error) {
		return "invalid";
	}
}
/**
* Check system, editor, and browser reservations using expanded physical modifiers.
* @param binding - normalized candidate.
* @param runtime - receiving application shell.
* @param platform - receiving device.
* @returns the rejection reason, or null when this combination is allowed.
*/
function bindingIssue(binding, runtime, platform) {
	const { code, modifiers } = binding;
	if (runtime === "desktop" && (platform === "windows" || platform === "macos")) return null;
	if (binding.secondCode !== void 0) return "unsupported-key";
	if (modifiers.length === 0 || modifiers.every((modifier) => modifier === "shift")) return "modifier-required";
	if ((platform === "windows" || platform === "macos") && modifiers.length >= 3) return null;
	if (runtime === "web" && (platform === "windows" || platform === "macos") && isWebBindingAllowed(binding, platform)) return null;
	const primary = modifiers.includes(platform === "macos" ? "meta" : "control");
	if ([
		"Escape",
		"Tab",
		"Space",
		"Backspace",
		"Delete",
		"ArrowUp",
		"ArrowDown",
		"ArrowLeft",
		"ArrowRight"
	].includes(code) || code === "Enter" && !modifiers.includes("alt") || primary && [
		"KeyC",
		"KeyV",
		"KeyX",
		"KeyZ",
		"KeyY",
		"KeyQ",
		"KeyH"
	].includes(code) || primary && code === "KeyA" && !modifiers.includes("shift") || platform !== "macos" && (modifiers.includes("meta") || modifiers.includes("alt") && ["F4", "F2"].includes(code)) || platform === "macos" && modifiers.includes("control") && modifiers.includes("meta") || platform === "macos" && modifiers.includes("alt") && !primary) return "reserved";
	if (runtime === "web" && !isWebBindingAllowed(binding, platform)) return "unsupported-browser";
	return null;
}
/**
* Select the command owner's explicit default for one device profile.
* @param definition - command identity and per-profile defaults.
* @param runtime - receiving shell.
* @param platform - receiving device.
* @returns the declared physical binding, or undefined for an unbound action.
*/
function resolveShortcutDefault(definition, runtime, platform) {
	return definition.defaults[`${runtime}:${platform}`];
}
/**
* Resolve overrides and conflicts independently of registration order. Explicit overrides displace defaults.
* @param definitions - active commands.
* @param document - accepted preferences.
* @param runtime - receiving shell.
* @param platform - receiving device.
* @returns every active command, including unavailable conflicting bindings.
*/
function effectiveShortcuts(definitions, document, runtime, platform) {
	const overrides = document.profiles[`${runtime}:${platform}`] ?? {};
	const fixed = definitions.flatMap((row) => row.fixed?.map((binding) => ({
		id: row.id,
		binding: normalizeBinding(binding, platform)
	})) ?? []);
	const rows = definitions.filter((row) => row.fixed === void 0).map(({ id, defaults }) => {
		const modified = Object.hasOwn(overrides, id);
		const candidate = modified ? overrides[id] : resolveShortcutDefault({
			id,
			defaults
		}, runtime, platform);
		const binding = candidate == null ? null : normalizeBinding(candidate, platform);
		return {
			id,
			binding,
			modified,
			issue: binding === null ? null : bindingIssue(binding, runtime, platform)
		};
	});
	return rows.map((row) => {
		const binding = row.binding;
		return {
			...row,
			conflicts: binding === null ? [] : [...new Set([...rows.filter((other) => other.id !== row.id && other.binding !== null && other.issue === null && overlappingBindings(other.binding, binding) && (!row.modified || other.modified)).map((other) => other.id), ...fixed.filter((other) => overlappingBindings(other.binding, binding)).map((other) => other.id)])]
		};
	});
}
/**
* Detect identical combinations or a single key contained in a two-key chord.
* @param left - normalized candidate.
* @param right - normalized occupied binding.
* @returns whether both bindings require the same modifiers and overlap.
*/
function overlappingBindings(left, right) {
	if (left.modifiers.join("+") !== right.modifiers.join("+")) return false;
	if (left.secondCode !== void 0 && right.secondCode !== void 0) return bindingKey(left) === bindingKey(right);
	return [left.code, left.secondCode].some((code) => code !== void 0 && (code === right.code || code === right.secondCode));
}
/**
* Apply an edit without modifying other profiles or dormant overrides.
* @param document - accepted document.
* @param edit - validated operation.
* @param runtime - current shell.
* @param platform - current device.
* @returns the candidate document, pending conflict checks and durable storage.
*/
function editShortcutDocument(document, edit, runtime, platform) {
	const schemaVersion = runtime === "desktop" && (platform === "macos" || platform === "windows") ? 2 : document.schemaVersion;
	const profile = `${runtime}:${platform}`;
	let overrides = { ...document.profiles[profile] };
	switch (edit.type) {
		case "set":
			overrides[edit.id] = edit.binding;
			break;
		case "reset": {
			const { [edit.id]: _removed, ...remaining } = overrides;
			overrides = remaining;
			break;
		}
		case "reset-all":
			overrides = {};
			break;
		/* v8 ignore next -- parseShortcutEdit validates this closed union before persistence. */
		default: return assertNever(edit, "shortcut edit");
	}
	return {
		schemaVersion,
		profiles: {
			...document.profiles,
			[profile]: overrides
		}
	};
}
//#endregion
//#region lib/types/persistence.js
/** Serialized preference transactions; storage owners publish only accepted writes or read diagnostics. */
/**
* Create a disabled initial snapshot for asynchronous adapter startup.
* @returns a fresh configuration with no accepted persisted state.
*/
function initialShortcutConfig() {
	return {
		revision: randomUUID(),
		sequence: 0,
		document: {
			schemaVersion: 1,
			profiles: {}
		},
		status: "loading",
		error: null,
		usingDefaults: true
	};
}
/** Single-writer coordinator shared by localStorage and Electron's atomic file adapter. */
/**
* Single-writer coordinator shared by browser and native preference stores.
* Constructed with an options bag to stay within the repository parameter limit.
*/
var ShortcutPersistence = class {
	/** Backing store read and write operations. */
	storage;
	/** Shortcut runtime (`desktop`). */
	runtime;
	/** Shortcut platform (`linux`). */
	platform;
	/** Whether edits re-read the backing store first. */
	rereadBeforeWrite;
	/** Snapshot listener notified after every accepted change. */
	publish;
	/** Latest accepted snapshot. */
	snapshot = initialShortcutConfig();
	/** Last raw string read from or written to storage. */
	raw;
	/** Serialization queue for reads and edits. */
	queue = Promise.resolve();
	/** Active shortcut definitions. */
	definitions = null;
	/** Whether this coordinator is still active. */
	active = true;
	/**
	* @param options - storage plus persistence context and publish callback.
	*/
	constructor(options) {
		this.storage = options.storage;
		this.runtime = options.runtime;
		this.platform = options.platform;
		this.rereadBeforeWrite = options.rereadBeforeWrite;
		this.publish = options.publish;
	}
	/**
	* Install or revoke a product catalog and invalidate drafts from its previous lifetime.
	* @param definitions - current trusted definitions, or null while the product is not ready.
	*/
	setDefinitions(definitions) {
		this.definitions = definitions;
		this.accept({ ...this.snapshot });
	}
	/** Stop accepting edits or publishing late completions. */
	dispose() {
		this.active = false;
	}
	/**
	* Read the current file; failures retain the last accepted document and disable ordinary writes.
	* @returns the accepted snapshot or diagnostic snapshot.
	*/
	readCurrent() {
		return this.serialize(() => this.read());
	}
	/**
	* Compare the draft revision, validate the complete candidate, then persist before publishing.
	* @param edit - constrained preference operation.
	* @param revision - state against which the user reviewed the edit.
	* @returns a classified outcome and the currently accepted snapshot.
	*/
	edit(edit, revision) {
		return this.serialize(async () => {
			if (this.rereadBeforeWrite) await this.read();
			const result = (status) => ({ status, snapshot: this.snapshot });
			if (!this.active || this.definitions === null || this.snapshot.status === "loading") return result("not-ready");
			if (revision !== this.snapshot.revision) return result("stale");
			if (this.snapshot.status === "unreadable") return result("unreadable");
			if ((edit.type === "set" || edit.type === "reset") && !this.definitions.some((row) => row.id === edit.id && row.fixed === void 0)) return result("not-ready");
			const document = editShortcutDocument(this.snapshot.document, edit, this.runtime, this.platform);
			const rows = effectiveShortcuts(this.definitions, document, this.runtime, this.platform);
			const invalid = rows.find((row) => (edit.type === "reset-all" || row.id === edit.id) && (row.issue !== null || row.conflicts.length > 0));
			const displaced = edit.type === "set" ? rows.find((row) => row.conflicts.includes(edit.id)) : void 0;
			if (invalid !== void 0 || displaced !== void 0) return {
				...result("conflict"),
				...invalid?.issue ? { issue: invalid.issue } : {},
				conflicts: invalid?.conflicts.length ? invalid.conflicts : displaced === void 0 ? [] : [displaced.id]
			};
			try {
				const raw = `${JSON.stringify(document, null, 2)}\n`;
				await this.storage.write(raw);
				this.raw = raw;
				this.accept({
					...this.snapshot,
					document,
					status: "ready",
					error: null,
					usingDefaults: false
				});
				return result("saved");
			} catch (_error) {
				return result("write-failed");
			}
		});
	}
	/** Enqueue an operation so reads and writes never interleave. */
	serialize(operation) {
		const next = this.queue.then(operation);
		this.queue = next.catch(() => void 0);
		return next;
	}
	/** Commit a snapshot, assign sequence and revision, and notify listeners. */
	accept(snapshot) {
		this.snapshot = {
			...snapshot,
			sequence: this.snapshot.sequence + 1,
			revision: randomUUID()
		};
		if (!this.active) return;
		try {
			this.publish(this.snapshot);
		} catch (error) {
			console.error("Shortcut configuration subscriber failed:", error);
		}
	}
	/** Read backing storage and update the snapshot if the raw value changed. */
	async read() {
		let raw;
		try {
			raw = await this.storage.read();
		} catch (_error) {
			if (this.snapshot.error !== "read") this.accept({
				...this.snapshot,
				status: "unreadable",
				error: "read"
			});
			return this.snapshot;
		}
		if (raw === this.raw && this.snapshot.error !== "read") return this.snapshot;
		this.raw = raw;
		const document = parseShortcutDocument(raw);
		if (typeof document === "string") this.accept({
			...this.snapshot,
			status: "unreadable",
			error: document
		});
		else this.accept({
			...this.snapshot,
			document,
			status: "ready",
			error: null,
			usingDefaults: raw === null
		});
		return this.snapshot;
	}
};
//#endregion
