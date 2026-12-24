# Documentation

This directory is the operational source of truth for the homelab repository.

Last reviewed: 2026-12-24

## Guides

| Document | Purpose |
| --- | --- |
| [`repository-guide.md`](repository-guide.md) | Architecture, provisioning, validation, observability, security, and contribution workflow |
| [`monitoring-stack.md`](monitoring-stack.md) | OCI Docker Compose monitoring stack migration plan, B2 lifecycle, CI/CD, alert provisioning, and cutover (English) |
| [`monitoring-stack.ja.md`](monitoring-stack.ja.md) | OCI の Docker Compose 監視スタック移行計画（B2 ライフサイクル、CI/CD、アラート provisioning、切り替え）（日本語） |
| [`monitoring-stack-implementation.ja.md`](monitoring-stack-implementation.ja.md) | OCI 監視スタック移行の実装フェーズ、検証、ロールバック、未決定事項（日本語） |
| [`monitoring-phase-b-runbook.ja.md`](monitoring-phase-b-runbook.ja.md) | Phase B（OCI リソース準備・IAM・DNS・VM 事前整備・完了検証）の実作業ランブック（日本語） |
| [`linstor-update.md`](linstor-update.md) | Safe LINSTOR package and Piraeus Operator update, verification, and rollback procedure |
| [`litellm-iniad.md`](litellm-iniad.md) | INIAD Anthropic API models through the LiteLLM gateway: registration, pre-registration health check, and verification |
| [`litellm-spend.md`](litellm-spend.md) | LiteLLM spend logs: where cost is recorded, how per-model-group and per-model cost is derived, and how to verify it |
| [`tailscale.md`](tailscale.md) | Tailscale Kubernetes Operator: tailnet exposure of cluster workloads, OAuth setup, and per-service configuration |

## Maintenance Rules

- Update the relevant guide in the same change as an infrastructure, deployment, or security behavior change.
- Record commands exactly as they should be run, including the required working directory.
- Keep environment-specific hostnames, IPs, and credentials out of narrative examples unless they are already committed operational endpoints.
