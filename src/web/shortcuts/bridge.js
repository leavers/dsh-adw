// Bridge glue concatenated after protocol.js inside one IIFE by shortcut_bridge.zig.
let persistenceInstance = null;
let bridgeRecordingCount = 0;

/** Send one JSON request to the native Zig handler and await its string reply. */
function postBridge(payload) {
	return window.webkit.messageHandlers.dshShortcuts.postMessage(
		JSON.stringify({ ...payload, token: bridgeToken })
	);
}

/** Expose the keyboard methods that desktop-mode shortcuts expect. */
const bridgeKeyboard = {
	/** Native input forwarding is unused on Linux; DOM keydown handles chords. */
	subscribe(_listener) {
		return () => {};
	},
	/** Close the current tab or window through the native bridge. */
	closeWindow() {
		return postBridge({ type: "closeWindow" });
	}
};

/** Create a GSettings adapter and its persistence coordinator for one service attempt. */
function createDesktopStorage() {
	const subscribers = new Set();
	const storage = {
		/** Read the persisted document string from GSettings, or null for defaults. */
		async read() {
			if (!persistence.active) return null;
			const raw = await postBridge({ type: "get" });
			return typeof raw === "string" && raw !== "" ? raw : null;
		},
		/** Persist the serialized ShortcutDocument into GSettings. */
		async write(raw) {
			await postBridge({ type: "write", raw });
		}
	};
	// shortcut: simultaneous edits within the same millisecond across two tabs can still overwrite; rereadBeforeWrite plus GSettings changed notifications bound the window.
	const persistence = new ShortcutPersistence({
		storage,
		runtime: "desktop",
		platform: "linux",
		rereadBeforeWrite: true,
		publish: (snapshot) => {
			for (const listener of subscribers) listener(snapshot);
		}
	});
	const adapter = {
		/** Supply command definitions and read the current persisted snapshot. */
		async get(definitions) {
			persistence.setDefinitions(definitions);
			return persistence.readCurrent();
		},
		/** Apply one validated edit transaction to the persisted document. */
		edit(edit, revision) {
			return persistence.edit(edit, revision);
		},
		/** Subscribe to configuration snapshots published by persistence. */
		subscribe(listener) {
			subscribers.add(listener);
			return () => subscribers.delete(listener);
		},
		/** Notify native code when shortcut recording starts or stops (refcounted per view). */
		async recording(active) {
			bridgeRecordingCount = Math.max(0, bridgeRecordingCount + (active ? 1 : -1));
			await postBridge({ type: "recording", active: bridgeRecordingCount > 0 });
		}
	};
	return { adapter, persistence };
}

window.__dshAdwShortcutsExternal = () => {
	if (persistenceInstance === null) return;
	void persistenceInstance.readCurrent();
};

/** Keep module factories from being wrapped twice. */
const wrappedFactories = new WeakSet();
/** Mark the service subclass added by this script. */
const PATCHED_CLASS = Symbol("dshAdwPatchedShortcuts");

/** Roll back the failed constructor's Cordis effects, newest first as in Fiber unload. */
function disposeNewEffects(disposables, before) {
	if (before === null) return;
	for (const dispose of [...disposables].reverse()) {
		if (before.has(dispose)) continue;
		try {
			// The provide disposer unregisters synchronously and releases its provision asynchronously.
			void Promise.resolve(dispose()).catch(() => {});
		} catch {
			// Continue rolling back the remaining effects if one cleanup throws.
		} finally {
			disposables.delete?.(dispose);
		}
	}
}

/** Prefer desktop:linux shortcuts with the upstream constructor as a fallback. */
function makePatchedClass(Original) {
	/** ShortcutsService running desktop:linux bindings while the page stays web. */
	class PatchedShortcutsService extends Original {
		/** Inject desktop globals for the first construction attempt, then restore them. */
		constructor(...args) {
			const html = document.documentElement;
			const hadPlatform = html.hasAttribute("data-platform");
			const previousPlatform = html.getAttribute("data-platform");
			const hadBridge = Object.prototype.hasOwnProperty.call(window, "dshDesktop");
			const previousBridge = window.dshDesktop;
			const disposables = args[0]?.fiber?._disposables;
			const before = typeof disposables?.[Symbol.iterator] === "function"
				? new Set(disposables)
				: null;
			let desktop;
			let failure;
			try {
				desktop = createDesktopStorage();
				persistenceInstance = desktop.persistence;
				html.dataset.platform = "linux";
				window.dshDesktop = { keyboard: bridgeKeyboard, shortcuts: desktop.adapter };
				super(...args);
				return;
			} catch (error) {
				failure = error;
			} finally {
				if (hadPlatform) html.setAttribute("data-platform", previousPlatform);
				else delete html.dataset.platform;
				if (hadBridge) window.dshDesktop = previousBridge;
				else delete window.dshDesktop;
			}
			desktop?.persistence.dispose();
			if (desktop?.persistence === persistenceInstance) persistenceInstance = null;
			disposeNewEffects(disposables, before);
			console.warn("dsh-adw shortcut bridge: desktop construction failed, falling back to web ShortcutsService", failure);
			return Reflect.construct(Original, args, Original);
		}

		/** Close the active tab or window via the bridge (native guards apply). */
		closeWindow() {
			return bridgeKeyboard.closeWindow();
		}
	}
	Object.defineProperty(PatchedShortcutsService, PATCHED_CLASS, { value: true });
	if (Original.inject) {
		Object.defineProperty(PatchedShortcutsService, "inject", {
			value: Original.inject,
			configurable: true,
			writable: true
		});
	}
	return PatchedShortcutsService;
}

/** Wrap the shortcuts client module factory so it exports PatchedShortcutsService. */
function wrapRegistration(registration) {
	if (!registration || typeof registration.factory !== "function") return registration;
	if (registration.chunk !== undefined) {
		if (registration.id === "@deepseek-ai/dsh-client-shortcuts") {
			console.warn("dsh-adw shortcut bridge skipped chunked shortcuts module");
		}
		return registration;
	}
	if (registration.id !== "@deepseek-ai/dsh-client-shortcuts") return registration;
	if (wrappedFactories.has(registration.factory)) return registration;
	const originalFactory = registration.factory;
	const wrappedFactory = function factory(require) {
		const Original = originalFactory(require);
		if (typeof Original !== "function" || Original[PATCHED_CLASS]) return Original;
		return makePatchedClass(Original);
	};
	wrappedFactories.add(wrappedFactory);
	return { ...registration, factory: wrappedFactory };
}

/** Wrap loader.load so live module registrations also pass through wrapRegistration. */
function wrapLoad(loader) {
	if (!loader || typeof loader.load !== "function") return;
	const current = loader.load;
	if (current.__dshAdwWrapped) return;
	const original = current.bind(loader);
	const wrapped = (registration) => original(wrapRegistration(registration));
	wrapped.__dshAdwWrapped = true;
	loader.load = wrapped;
}

/** Hook the page's __ModuleLoader__ facade to intercept the shortcuts module. */
function wrapLoader(loader) {
	if (!loader || loader.__dshAdwShortcutHooked) return loader;
	if (typeof loader.load !== "function" && typeof loader.create !== "function") {
		return loader;
	}
	Object.defineProperty(loader, "__dshAdwShortcutHooked", { value: true });
	if (Array.isArray(loader.pendingQueue)) {
		for (let i = 0; i < loader.pendingQueue.length; i++) {
			loader.pendingQueue[i] = wrapRegistration(loader.pendingQueue[i]);
		}
	}
	wrapLoad(loader);
	if (typeof loader.create !== "function") return loader;
	const originalCreate = loader.create.bind(loader);
	loader.create = (options) => {
		const nextOptions = Array.isArray(options?.staticModules)
			? { ...options, staticModules: options.staticModules.map(wrapRegistration) }
			: options;
		const system = originalCreate(nextOptions);
		// ClientModuleSystem replaces loader.load and drains pendingQueue in create().
		wrapLoad(loader);
		return system;
	};
	return loader;
}

let loaderInstance = null;
Object.defineProperty(window, "__ModuleLoader__", {
	configurable: true,
	/** Return the page's captured module loader facade. */
	get() {
		return loaderInstance;
	},
	/** Capture and wrap the module loader facade when dsh assigns it. */
	set(value) {
		loaderInstance = wrapLoader(value);
	}
});
