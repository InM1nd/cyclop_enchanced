const gemini = "https://gemini.google.com";
const assets = "https://www.gstatic.com/bg3/boq-bard-web/islands/assets/";
const host = "com.cyclop.gemini_usage";
const alarm = "sync-gemini-usage";
const signatureLifetime = 6 * 60 * 60 * 1000;

let syncing;

chrome.runtime.onInstalled.addListener(start);
chrome.runtime.onStartup.addListener(start);
chrome.action.onClicked.addListener(sync);
chrome.alarms.onAlarm.addListener(({ name }) => {
    if (name === alarm) sync();
});

function start() {
    chrome.alarms.create(alarm, { periodInMinutes: 2 });
    sync();
}

function sync() {
    syncing ??= syncOnce().finally(() => { syncing = undefined; });
    return syncing;
}

async function syncOnce() {
    let report;
    try {
        report = await readUsage();
    } catch (error) {
        report = { status: error instanceof SignedOut ? "signedOut" : "unavailable" };
    }

    let title;
    let synced = false;
    try {
        const reply = await chrome.runtime.sendNativeMessage(host, report);
        if (!reply?.ok) throw new Error("Cyclop rejected the report");
        synced = report.status === "ready";
        title = {
            ready: "Gemini limits synced. Click to refresh.",
            signedOut: "Sign in to Gemini in this Chrome profile, then click to refresh.",
            unavailable: "Gemini limits unavailable. Click to retry.",
        }[report.status];
    } catch {
        title = "Connect Gemini in Cyclop Settings, then click to retry.";
    }
    await chrome.action.setBadgeText({ text: synced ? "" : "!" });
    await chrome.action.setTitle({ title });
}

class SignedOut extends Error {}

async function readUsage() {
    const { signature } = await chrome.storage.local.get("signature");
    if (signature && Date.now() - signature.discoveredAt < signatureLifetime) {
        try {
            return await queryUsage(signature.id);
        } catch (error) {
            if (error instanceof SignedOut) throw error;
        }
    }

    const id = await discoverSignature();
    await chrome.storage.local.set({ signature: { id, discoveredAt: Date.now() } });
    return queryUsage(id);
}

// Gemini's own usage page uses a persisted GraphQL query. Its signature
// changes on deploy, so find it in the current page bundle.
async function discoverSignature() {
    const page = await getGemini(`${gemini}/usage`);
    const bundlePattern = /@messages\/assets\/(UsagePage(?:Surface|Loading)-[\w-]+\.js)/g;
    const bundles = new Set(Array.from(page.matchAll(bundlePattern), match => match[1]));
    for (const bundle of bundles) {
        const response = await fetch(assets + bundle, {
            credentials: "omit",
            signal: AbortSignal.timeout(8000),
        });
        if (!response.ok) continue;
        const script = await response.text();
        const signature = /id:`([^`]+)`,metadata:\{\},name:`UsagePageQuery`/.exec(script)?.[1];
        if (signature) return signature;
    }
    throw new Error("Gemini usage query not found");
}

async function getGemini(url) {
    const response = await fetch(url, { credentials: "include", signal: AbortSignal.timeout(8000) });
    if (response.status === 401 || response.status === 403 || new URL(response.url).origin !== gemini) {
        throw new SignedOut();
    }
    if (!response.ok) throw new Error(`Gemini HTTP ${response.status}`);
    return response.text();
}

async function queryUsage(id) {
    const url = new URL("/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery", gemini);
    url.searchParams.set("query_signature", id);
    url.searchParams.set("variables", JSON.stringify({
        g1Request: { entrypoints: [] },
        workspaceRequest: { recommendationsForSurfaceRequests: [] },
    }));
    return parseUsage(await getGemini(url));
}

function parseUsage(body) {
    const data = JSON.parse(body.replace(/^\s*\)\]\}'\s*/, ""));
    const payloads = Array.isArray(data) ? data : [data];
    for (const payload of payloads) {
        const pools = payload?.data?.viewer?.rpcs?.getUsageInfo?.pools;
        if (!Array.isArray(pools)) continue;

        const fiveHour = readWindow(pools, "GXU_FIVE_HOURLY");
        const weekly = readWindow(pools, "GXU_WEEKLY");
        if (fiveHour || weekly) return { status: "ready", fiveHour, weekly };
        return { status: "unavailable" };
    }

    const denied = payloads.some(payload => payload?.errors?.some(error =>
        error.path?.join(".") === "viewer.rpcs.getUsageInfo" &&
        [7, 16].includes(error.extensions?.status?.code)
    ));
    if (denied) throw new SignedOut();
    throw new Error("Missing Gemini usage data");
}

function readWindow(pools, type) {
    const pool = pools.find(pool => pool?.poolType === type);
    if (!Number.isFinite(pool?.percentageUsed) || pool.percentageUsed < 0) return undefined;

    const reset = Date.parse(pool.gxu?.windowRefreshesAt);
    return {
        usedPercent: Math.min(pool.percentageUsed * 100, 100),
        resetEpochSeconds: Number.isFinite(reset) ? reset / 1000 : undefined,
    };
}
