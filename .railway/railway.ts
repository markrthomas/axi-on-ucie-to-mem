import { defineRailway, github, project, service } from "railway/iac";

// Railway Infrastructure as Code for a DV repo: replaces railway.toml (Config as Code stops being read 2027-01-01).
// Apply from the repo root with the Railway CLI: `railway config plan`, review, then `railway config apply`.
// Names must match the project/service as Railway shows them: confirm with `railway config pull --json` before
// `railway config plan` (dv-swarm-kit docs/railway-iac.md).  No swarm service in this repo yet - add one from the
// kit template (templates/railway.ts) when it gets one.

const REPO = "markrthomas/axi-on-ucie-to-mem";
const GB = 1024 ** 3;

// Shared by every service: run-to-completion jobs on the prebuilt toolchain image (docker/Dockerfile.railway
// starts FROM CI's ghcr.io/.../dv-tools:tools-main), never restarted, 8 vCPU / 8 GB.
const batchDeploy = {
  restartPolicyType: "NEVER" as const,
  limitOverride: { containers: { cpu: 8, memoryBytes: 8 * GB } },
};

export default defineRailway(() => {
  // Batch: `make ci` + metrics, published to the metrics-data branch.  Auto-deploys on non-docs pushes to main.
  const batch = service("axi-on-ucie-to-mem", {
    source: github(REPO, { branch: "main" }),
    build: {
      builder: "DOCKERFILE",
      dockerfilePath: "docker/Dockerfile.railway",
      watchPatterns: ["**", "!**/*.md", "!docs/**", "!doc/**", "!.github/**", "!LICENSE*"],
    },
    deploy: { ...batchDeploy, startCommand: "docker/entrypoint.sh ci" },
  });

  return project("axi-on-ucie-to-mem", {
    resources: [batch],
    // Variables (tokens, WITH_CLAUDE) stay in Railway: IaC neither reads nor writes them.
    variables: { managed: false },
  });
});
