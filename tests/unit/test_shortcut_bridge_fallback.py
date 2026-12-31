"""Exercise the injected shortcut bridge with a simulated page and Cordis fiber."""

from __future__ import annotations

import shutil
import subprocess
from pathlib import Path

import pytest

pytestmark = [
    pytest.mark.domain_window,
    pytest.mark.domain_webview,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_unit,
]

BRIDGE_DIR = Path(__file__).resolve().parents[2] / "src/web/shortcuts"

HARNESS = r"""
const assert = require('node:assert/strict');
const { webcrypto } = require('node:crypto');
const { readFileSync } = require('node:fs');
const { runInNewContext } = require('node:vm');

const html = {
    dataset: {},
    hasAttribute(name) {
        assert.equal(name, 'data-platform');
        return Object.hasOwn(this.dataset, 'platform');
    },
    getAttribute(name) {
        assert.equal(name, 'data-platform');
        return this.dataset.platform ?? null;
    },
    setAttribute(name, value) {
        assert.equal(name, 'data-platform');
        this.dataset.platform = value;
    },
};
const messages = [];
const warnings = [];
const keydownListeners = new Set();
const window = {
    addEventListener(event, listener) {
        assert.equal(event, 'keydown');
        keydownListeners.add(listener);
    },
    removeEventListener(event, listener) {
        assert.equal(event, 'keydown');
        assert.ok(keydownListeners.delete(listener));
    },
    webkit: { messageHandlers: { dshShortcuts: {
        async postMessage(raw) {
            messages.push(JSON.parse(raw));
            return '';
        },
    } } },
};
const [protocol, bridge] = process.argv.slice(1).map(path => {
    return readFileSync(path, 'utf8');
});
runInNewContext(`(function(){
"use strict";
const bridgeToken = "test-token";
${protocol}
${bridge}
})();`, {
    window,
    document: { documentElement: html },
    crypto: webcrypto,
    console: { ...console, warn: (...args) => warnings.push(args) },
});

function patch(Original) {
    window.__ModuleLoader__ = { load: registration => registration.factory() };
    return window.__ModuleLoader__.load({
        id: '@deepseek-ai/dsh-client-shortcuts',
        factory: () => Original,
    });
}

class DisposableList extends Set {
    push(dispose) { this.add(dispose); }
}

function makeContext() {
    const disposables = new DisposableList();
    const provisions = new Set();
    const store = new Map();
    const context = {
        fiber: { _disposables: disposables, provisions },
        effect(setup) {
            const cleanup = setup();
            const dispose = () => {
                const pending = cleanup();
                if (pending) return pending.finally(() => disposables.delete(dispose));
                disposables.delete(dispose);
            };
            disposables.push(dispose);
        },
        reflect: {
            store,
            provide(name, value) {
                assert.ok(!store.has(name), `${name} is already registered`);
                store.set(name, value);
                provisions.add(value);
                context.effect(() => async () => {
                    store.delete(name);
                    await Promise.resolve();
                    provisions.delete(value);
                });
            },
        },
    };
    return context;
}
const ctx = makeContext();
"""


def _run_bridge(scenario: str) -> None:
    # CI setup provides a PATH-accessible Node when the runner image lacks one.
    node = shutil.which("node")
    assert node is not None, "Node.js is required to run the shortcut bridge unit tests"
    result = subprocess.run(
        [
            node,
            "--unhandled-rejections=strict",
            "-e",
            HARNESS + scenario,
            str(BRIDGE_DIR / "protocol.js"),
            str(BRIDGE_DIR / "bridge.js"),
        ],
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )
    assert result.returncode == 0, result.stderr


def test_bridge_constructs_linux_desktop_shortcuts() -> None:
    _run_bridge(
        r"""
class Original {
    static inject = ['locale'];
    constructor(context) {
        this.runtime = html.dataset.platform === undefined ? 'web' : 'desktop';
        this.platform = html.dataset.platform;
        this.keyboard = window.dshDesktop?.keyboard;
        this.adapter = window.dshDesktop?.shortcuts;
        context.reflect.provide('shortcuts', this);
    }
}

(async () => {
    const Patched = patch(Original);
    const service = new Patched(ctx);
    assert.ok(service instanceof Original);
    assert.ok(service instanceof Patched);
    assert.equal(Patched.inject, Original.inject);
    assert.equal(ctx.reflect.store.get('shortcuts'), service);
    assert.equal(service.runtime, 'desktop');
    assert.equal(service.platform, 'linux');
    assert.ok(service.keyboard);
    assert.ok(!html.hasAttribute('data-platform'));
    assert.ok(!Object.hasOwn(window, 'dshDesktop'));
    assert.deepEqual(warnings, []);

    await service.closeWindow();
    window.__dshAdwShortcutsExternal();
    await new Promise(setImmediate);
    assert.deepEqual(messages, [
        { type: 'closeWindow', token: 'test-token' },
        { type: 'get', token: 'test-token' },
    ]);
})();
"""
    )


FAILED_CONSTRUCTION = r"""
const previousBridge = { keyboard: 'prior keyboard' };
window.dshDesktop = previousBridge;
const error = new Error('upstream constructor changed');
const preexisting = () => assert.fail('pre-existing effect was disposed');
const disposables = ctx.fiber._disposables;
disposables.push(preexisting);
let failedRead;
let partial;
let preferenceCleanup = 0;
let throwCleanup = 0;
let rejectCleanup = 0;
let snapshots = 0;
let configurations = 0;

class Original {
    constructor(context) {
        assert.equal(context, ctx);
        this.runtime = html.dataset.platform === undefined ? 'web' : 'desktop';
        this.keyboard = this.runtime === 'desktop'
            ? window.dshDesktop?.keyboard : undefined;
        if (this.runtime === 'web') {
            assert.equal(new.target, Original);
            assert.equal(this.keyboard, undefined);
            assert.ok(!html.hasAttribute('data-platform'));
            assert.equal(window.dshDesktop, previousBridge);
            assert.deepEqual([...disposables], [preexisting]);
            assert.equal(keydownListeners.size, 0);
            assert.equal(preferenceCleanup, 1);
        }
        context.reflect.provide('shortcuts', this);
        if (this.runtime === 'web') return;

        partial = this;
        let active = true;
        const adapter = window.dshDesktop.shortcuts;
        context.effect(() => {
            const off = adapter.subscribe(() => {});
            return () => {
                active = false;
                off();
                preferenceCleanup++;
            };
        });
        // Even a subscriber without a Cordis effect must stop receiving failed state.
        adapter.subscribe(() => snapshots++);
        failedRead = adapter.get([]).then(() => {
            if (active) configurations++;
        });
        context.effect(() => {
            const keydown = () => {};
            window.addEventListener('keydown', keydown);
            return () => window.removeEventListener('keydown', keydown);
        });
        disposables.push(() => {
            rejectCleanup++;
            return Promise.reject(new Error('asynchronous cleanup failed'));
        });
        disposables.push(() => {
            throwCleanup++;
            throw new Error('synchronous cleanup failed');
        });
        throw error;
    }
}

(async () => {
    // An earlier desktop construction may have left a persistence coordinator.
    const Earlier = patch(class Earlier {});
    new Earlier();
    const Patched = patch(Original);
    const service = new Patched(ctx);
    assert.ok(service instanceof Original);
    assert.ok(!(service instanceof Patched));
    assert.equal(service.runtime, 'web');
    assert.equal(service.keyboard, undefined);
    assert.equal(throwCleanup, 1);
    assert.equal(rejectCleanup, 1);
    assert.equal(ctx.reflect.store.get('shortcuts'), service);
    assert.equal(warnings.length, 1);
    assert.match(warnings[0][0], /desktop construction failed, falling back/);
    assert.equal(warnings[0][1], error);

    const initialSnapshots = snapshots;
    window.__dshAdwShortcutsExternal();
    await failedRead;
    await new Promise(setImmediate);
    assert.ok(!ctx.fiber.provisions.has(partial));
    assert.deepEqual([...ctx.fiber.provisions], [service]);
    assert.equal(configurations, 0);
    assert.equal(snapshots, initialSnapshots);
    assert.deepEqual(messages, []);
})();
"""


def test_bridge_rolls_back_failed_desktop_construction() -> None:
    _run_bridge(FAILED_CONSTRUCTION)


def test_bridge_restores_existing_platform_and_bridge_before_retry() -> None:
    _run_bridge(
        r"""
const previousBridge = { keyboard: 'prior keyboard' };
html.dataset.platform = 'windows';
window.dshDesktop = previousBridge;
let calls = 0;

class Original {
    constructor() {
        calls++;
        if (calls === 1) {
            assert.equal(html.dataset.platform, 'linux');
            assert.notEqual(window.dshDesktop, previousBridge);
            throw undefined;
        }
        assert.equal(new.target, Original);
        assert.equal(html.getAttribute('data-platform'), 'windows');
        assert.equal(window.dshDesktop, previousBridge);
    }
}

const Patched = patch(Original);
assert.ok(new Patched() instanceof Original);
assert.equal(calls, 2);
assert.equal(html.getAttribute('data-platform'), 'windows');
assert.equal(window.dshDesktop, previousBridge);
assert.equal(warnings.length, 1);
assert.equal(warnings[0][1], undefined);
"""
    )
