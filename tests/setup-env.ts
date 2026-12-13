/**
 * Test preload: the suite asserts config precedence from a pristine
 * environment, so strip the operator's real .env values before any test runs.
 */
for (const key of ["MRC_TOKEN", "MRC_SERVER", "MRC_NAME", "MRC_TAGS", "MRC_LOG_LEVEL", "MRC_HOST", "MRC_PORT",
  "MRC_MCP_HTTP_PORT", "MRC_JOB_TIMEOUT_MS", "MRC_MAX_JOBS_PER_AGENT", "MRC_MAX_JOBS_PER_MIN",
  "MRC_JOB_HISTORY_MAX", "MRC_JOB_HISTORY_TTL_MS",
  "MRC_AUTO_UPDATE", "MRC_TLS_INSECURE", "MRC_AGENT_LATEST_VERSION",
  "MRC_AGENT_PASCAL_PATH", "MRC_AGENT_PASCAL_BINARY_URL", "MRC_AGENT_PASCAL_BINARY_UNC",
  "MRC_AGENT_PASCAL_BINARY_SHA256", "MCP_URL", "MCP_BEARER"]) {
  delete process.env[key];
}
