import { defineRailway, github, preserve, project, service, volume } from "railway/iac";

// Railway Infrastructure as Code authoring file for the Saga Hermes Agent project.
// This replaces railway.toml (Config as Code), which Railway stops reading on
// 2027-01-01. Railway does not read .railway/ during deploys: after editing this
// file run `railway config plan`, then `railway config apply` (see README.md).
export default defineRailway(() => {
  const hermesAgentVolume = volume("hermes-agent-volume", {
    alerts: { usage: { "100": {}, "80": {}, "95": {} } },
    allowOnlineResize: true,
    region: "europe-west4-drams3a",
    sizeMB: 150000,
  });

  const hermesAgent = service("hermes-agent", {
    source: github("workflow-llc/hermes-agent-railway-template", { branch: "main" }),
    build: {
      buildEnvironment: "V3",
      builder: "DOCKERFILE",
      dockerfilePath: "Dockerfile",
    },
    deploy: {
      healthcheckPath: "/api/status",
      // Container boot (s6 stage2: UID check, volume chown, config seed, skills sync) runs
      // 3.5-5.3 min against a 73 GB /data volume. Railway's default health-check window is
      // 5m0s, so a slow boot used to fail the deploy outright — on 2026-10-16 the nightly
      // redeploy was marked FAILED after 11 attempts and left the service with no healthy
      // replica for 5h35m. A cold image upgrade (config migration 57 -> 59 + rebuilt Python
      // dependency env) can push boot to ~9 min before gateway init even finishes; on
      // 2026-12-15 a 900s window expired before /api/status came up. Keep this well above
      // the worst observed boot.
      // 3600 seconds (1800 in railway.toml, 900 before 2026-12-15): boots have taken up to
      // 31 minutes, and restartPolicyType NEVER does not retry a failed deploy, so the
      // window has to cover the worst observed boot on the first attempt.
      healthcheckTimeout: 3600,
      limitOverride: { containers: { cpu: 24, memoryBytes: 24000000000 } },
      // NEVER: a crashed or unresponsive container is not restarted automatically.
      // ON_FAILURE retried the 2026-10-16 deploy 11 times (10 x healthcheckTimeout) and left
      // the service with no healthy replica for 5h35m; one clean attempt and a person is
      // preferred over hours of failed retries. Gateway process crashes are still restarted
      // inside the container by s6 and the event-loop liveness watchdog, and the nightly
      // redeploy refreshes the container daily.
      restartPolicyType: "NEVER",
      // Kept from railway.toml to stay identical to the previous declared settings. Railway
      // only applies restartPolicyMaxRetries to ON_FAILURE, so it is inert under NEVER.
      restartPolicyMaxRetries: 10,
      startCommand: "/usr/local/bin/hermes-railway-entrypoint gateway run",
    },
    replicas: { "europe-west4-drams3a": 1 },
    volumeMounts: { "/data": hermesAgentVolume },
    env: {
      ADMIN_PASSWORD: preserve(),
      ADMIN_USERNAME: preserve(),
      AGENT_BROWSER_ARGS: preserve(),
      HERMES_DASHBOARD_PORT: preserve(),
      PORT: preserve(),
    },
  });

  return project("Saga Hermes Agent", {
    variables: { managed: true },
    resources: [hermesAgent, hermesAgentVolume],
  });
});
