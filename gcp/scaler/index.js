"use strict";
// The CodePress runner pool scaler: a Cloud Run function that Cloud Scheduler
// calls every minute. It asks CodePress how many servers the join key needs
// (GET <api_base>/v1/runner-hosts/join-keys/demand, authenticated by the key)
// and sets the managed instance group's size, never above max_servers.
//
// It grows the group to demand at once. It shrinks only to zero, once demand
// is zero: the group chooses which server to delete, and while demand is
// above zero any server may be running a session. CodePress holds the last
// non-zero demand for a while after sessions end, so a quiet group reaches
// zero a few minutes after its last session.
//
// No dependencies beyond Node's fetch: the token comes from the metadata
// server, the key from Secret Manager's REST API, the resize from Compute
// Engine's REST API.

const METADATA_TOKEN_URL =
  "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token";

/** The size to set: demand capped at maxServers; shrink only to zero. */
function targetSize({ demand, current, maxServers }) {
  const cap = Math.max(0, Math.floor(maxServers));
  const want = Math.min(Math.max(0, Math.floor(demand)), cap);
  if (want >= current) return want;
  if (want === 0) return 0;
  return Math.min(current, cap);
}

function readConfig(env) {
  const config = {
    apiBase: (env.CODEPRESS_API_BASE || "https://api.codepress.dev").replace(
      /\/+$/,
      "",
    ),
    secretName: env.CODEPRESS_JOIN_KEY_SECRET,
    project: env.CODEPRESS_PROJECT,
    region: env.CODEPRESS_REGION,
    group: env.CODEPRESS_GROUP,
    maxServers: Number(env.CODEPRESS_MAX_SERVERS),
    timeoutMs: Number(env.CODEPRESS_HTTP_TIMEOUT_MS || 15000),
  };
  for (const [name, value] of Object.entries(config)) {
    if (value === undefined || value === "" || Number.isNaN(value)) {
      throw new Error(`The scaler is missing its ${name} setting.`);
    }
  }
  return config;
}

async function request(fetchImpl, url, init, timeoutMs, what) {
  let response;
  try {
    response = await fetchImpl(url, {
      ...init,
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch (error) {
    throw new Error(`${what}: ${error && error.message ? error.message : error}`);
  }
  if (!response.ok) {
    throw new Error(`${what}: HTTP ${response.status}`);
  }
  try {
    return await response.json();
  } catch {
    throw new Error(`${what}: the answer is not JSON`);
  }
}

/** One scaler run. Any failure throws before the resize, leaving the size as it was. */
async function scaleOnce({ fetchImpl, env, log = console }) {
  const config = readConfig(env);
  const { access_token: token } = await request(
    fetchImpl,
    METADATA_TOKEN_URL,
    { headers: { "Metadata-Flavor": "Google" } },
    config.timeoutMs,
    "Reading this function's access token",
  );
  const auth = { Authorization: `Bearer ${token}` };

  const secret = await request(
    fetchImpl,
    `https://secretmanager.googleapis.com/v1/${config.secretName}/versions/latest:access`,
    { headers: auth },
    config.timeoutMs,
    "Reading the join key from Secret Manager",
  );
  const joinKey = Buffer.from(secret.payload.data, "base64")
    .toString("utf8")
    .trim();

  const answer = await request(
    fetchImpl,
    `${config.apiBase}/v1/runner-hosts/join-keys/demand`,
    { headers: { Authorization: `Bearer ${joinKey}`, Accept: "application/json" } },
    config.timeoutMs,
    "Reading demand from CodePress",
  );
  const demand = answer && answer.servers;
  if (!Number.isSafeInteger(demand) || demand < 0) {
    throw new Error("Reading demand from CodePress: the answer has no servers count");
  }

  const groupUrl = `https://compute.googleapis.com/compute/v1/projects/${encodeURIComponent(
    config.project,
  )}/regions/${encodeURIComponent(config.region)}/instanceGroupManagers/${encodeURIComponent(
    config.group,
  )}`;
  const group = await request(
    fetchImpl,
    groupUrl,
    { headers: auth },
    config.timeoutMs,
    "Reading the instance group",
  );
  const current = Number(group.targetSize) || 0;
  const size = targetSize({ demand, current, maxServers: config.maxServers });

  if (size !== current) {
    await request(
      fetchImpl,
      `${groupUrl}/resize?size=${size}`,
      { method: "POST", headers: auth },
      config.timeoutMs,
      "Resizing the instance group",
    );
  }
  const result = { demand, current, size, resized: size !== current };
  log.log(JSON.stringify({ message: "codepress scaler", ...result }));
  return result;
}

/** HTTP entry point (Cloud Scheduler posts here every minute). */
async function scale(req, res) {
  try {
    res.status(200).json(await scaleOnce({ fetchImpl: fetch, env: process.env }));
  } catch (error) {
    console.error(
      JSON.stringify({
        severity: "ERROR",
        message: `codepress scaler: ${error.message}; the group's size is unchanged`,
      }),
    );
    res.status(502).json({ error: error.message });
  }
}

module.exports = { scale, scaleOnce, targetSize };
