# 監視スタック OCI 移行の実装計画

最終確認: 2026-12-24

ステータス: Phase A（リポジトリ実装とローカル検証）完了済みです。クラスタ、OCI、DNS、デプロイ状態は変更していません。このドキュメントは実装前の合意事項と作業順序、および Phase A の実装結果を記録するものです。

関連ドキュメント: [monitoring-stack.ja.md](monitoring-stack.ja.md)

`monitoring-stack.ja.md` は初期設計を含む包括的な計画です。このドキュメントは、その後に確定した次の変更を優先します。

- Loki のオブジェクトストレージは Backblaze B2 ではなく OCI Object Storage を使う
- Grafana の設定 DB は OCI HeatWave MySQL Always Free を使う
- heartbeat / dead-man switch は OCI Monitoring を使う
- デプロイは GitHub Actions から SSH 経由で Ansible を実行する（GitHub Actions 用に新規 SSH ユーザーを作成する）
- SSH hardening とユーザー設計の具体実装は後続タスクとし、この計画の初期実装スコープから外す

## 目的

監視対象であるホームラボとは独立した障害ドメインで、アラート評価と通知を継続できるようにします。主目的はコスト削減やデータ耐久性ではなく、ホームラボ全体、ネットワーク、k3s、または主要収集コンポーネントが停止した場合でも通知を受け取ることです。

## 確定済み方針

| 項目 | 決定 |
| --- | --- |
| 移行の主目的 | 独立アラート |
| メトリクス保存 | シングルノード VictoriaMetrics |
| ログ保存 | モノリシック Loki（保持期間 90日 / `2160h`） |
| ログの chunks / index | OCI Object Storage（未完了 multipart 削除 7日、安全網 Lifecycle 120日） |
| Grafana DB | OCI HeatWave MySQL Always Free（日次 `mysqldump` を 30日保持） |
| 実行基盤 | 単一 OCI VM 上の Docker Compose |
| エッジ | ホスト nginx / certbot（Tailscale は使わず公開 HTTPS を維持。取り込み口は nginx Basic Auth、Grafana は Grafana 自身のログインのみ。certbot の更新監視・自動化は行わない） |
| 収集層 | オンプレミスに残す |
| オンプレ vmsingle | 14日保持のローカルバッファとして維持（Headlamp の Prometheus プラグイン依存を満たす） |
| デプロイ | GitHub Actions から SSH 経由で Ansible を実行（新規 SSH ユーザーを作成） |
| シークレット展開 | Ansible デプロイ時に .env / シークレットを生成・配置（起動時 op inject には依存しない） |
| heartbeat / dead-man switch | OCI Monitoring custom metric と absence alarm（検出時間は既存設定済み・スコープ外） |
| 通知 | Grafana は Discord、OCI Monitoring は email subscription（設定済み） |
| 過去データ | 移行しない |
| HA | 対象外。単一 OCI VM を受け入れる |

## スコープ

この実装で扱う範囲です。

- OCI VM 上で動く監視スタックの Compose 構成
- VictoriaMetrics、Loki、Grafana、node-exporter の設定
- OCI Object Storage を使う Loki 設定
- HeatWave MySQL を使う Grafana 設定
- オンプレミス `vmagent` からの remote write 二重化
- Fluent Bit からの Loki push 二重化
- Grafana ダッシュボード、アラートルール、コンタクトポイントの provisioning
- OCI Monitoring custom metric、absence alarm、Notifications による heartbeat
- GitHub Actions から Ansible を実行する CI/CD 構成
- 切り替え、検証、ロールバック、撤去手順

## スコープ外

次はこの初期実装では扱いません。

- SSH hardening とユーザー設計
- sshd 設定、deploy ユーザー、sudoers、forced command、host key pinning の具体的な実装
- OCI リソースの実際の作成または変更
- k3s、Argo CD、Fluent Bit、`vmagent` の実際の変更
- 過去メトリクス・ログのコピー
- 高可用性化
- `vmalert` / Alertmanager への移行
- push 型 node exporter メトリクス収集への全面移行
- Grafana の OAuth / OIDC 連携・2FA（IdP 連携）

SSH / ユーザー設計は後続タスクです。GitHub Actions による本番デプロイを有効化する前に、少なくとも使用する SSH ユーザー、認証、権限、host key verification、シークレット配布方法を決めて実装する必要があります。それまでは deploy workflow を実装しても、本番デプロイ用途では有効化しません。

## 目標アーキテクチャ

```text
オンプレミス
  node_exporter / k8s targets
    -> vmagent
    -> remote_write (HTTPS + Basic Auth) --+
                                             |
  journald / container logs                |
    -> Fluent Bit                          |
    -> Loki push (HTTPS + Basic Auth) -----+
                                             |
  k3s-router heartbeat                     |
    -> OCI Monitoring custom metric        |
                                             |
                                             v
OCI home region
  monitoring VM (public subnet)
    nginx / certbot
      -> Grafana        127.0.0.1:3000
      -> VictoriaMetrics 127.0.0.1:8428 (/api/v1/write のみ公開)
      -> Loki           127.0.0.1:3100 (/loki/api/v1/push のみ公開)

    Docker Compose
      - grafana
      - victoriametrics
      - loki
      - node-exporter

  HeatWave MySQL (private subnet)
    -> Grafana configuration database

  OCI Object Storage
    -> Loki chunks / TSDB index
    -> Grafana logical backup (別 bucket または別 prefix)

  OCI Monitoring
    -> homelab heartbeat custom metric
    -> monitoring-stack heartbeat custom metric
    -> absence alarm
    -> OCI Notifications
```

## 主要設計

### OCI VM リソース設計と同居サービス保護

対象 VM は既存サービスと同居する `VM.Standard.A1.Flex`（1 OCPU / 6 GB RAM、既存メモリ使用量 1.6 GB、zram 併用）を前提とします。監視スタックによる OOM や 1 OCPU 占有、既存 Docker 設定の上書きを防ぐため、次の制約を適用します。

- 物理メモリ上限の合計を `3,136 MiB`（約 `3.06 GiB`）、zram スワップ上限の合計を `640 MiB` に制限します。
- `cpu_shares` を Docker デフォルト（`1024`）より低く設定し、CPU 競合時は既存サービスを優先します。
- コンテナログのローテーション（`json-file`, `max-size: "10m"`, `max-file: "3"`）は `compose.yaml` の各サービスに設定し、`ansible/roles/monitoring_oci` では `monitoring_oci_configure_docker_daemon: false` をデフォルトとして既存 `/etc/docker/daemon.json` の上書きおよび Docker 再起動を防ぎます。

| サービス | `mem_limit` | `memswap_limit`（zram 枠） | `cpus` / `cpu_shares` | ランタイム制御 |
| --- | --- | --- | --- | --- |
| `victoriametrics` | `1536m` | `1792m`（`+256m`） | `0.6` / `512` | `-memory.allowedPercent=60`, `-search.maxConcurrentRequests=2`, `-search.maxMemoryPerQuery=256MiB`, `-search.maxWorkersPerQuery=1` |
| `loki` | `1024m` | `1280m`（`+256m`） | `0.6` / `512` | `GOMEMLIMIT=800MiB`, `GOMAXPROCS=1` |
| `grafana` | `512m` | `640m`（`+128m`） | `0.5` / `512` | `GOMEMLIMIT=400MiB` |
| `node-exporter` | `64m` | `64m`（`+0`） | `0.1` / `256` | — |
| **合計** | **`3,136 MiB`（約 `3.06 GiB`）** | **zram 上限 `640 MiB`** | 既存サービス優先 | — |

- バックグラウンドジョブは低優先度で実行します。
  - `grafana-mysql-backup.service`: `Nice=15`、`IOSchedulingClass=idle`、`CPUQuota=30%`
  - `oci-heartbeat.service`: `Nice=10`
- **zram 運用方針**: ホスト全体設定のため Ansible 管理外とし、手動設定します。推奨値は **容量 2〜3 GB・圧縮アルゴリズム `lz4`** です。zram は一時的なスパイクで OOM 死するのを防ぐ保険として使い、平常時にスワップが常態化する状態（GC + zram 圧縮による 1 OCPU 競合）は避けます。
- **スケールアップ / 保持期間見直しの判断基準**: VictoriaMetrics 180日保持は現行実測で定常 `21.8 GiB`（マージ余白込み推奨 `35〜40 GiB`）必要なため、ブートボリューム圧迫が懸念される場合は専用ボリューム分離または保持期間 `90d` への短縮を検討します。zram 使用の常態化や CPU 競合による既存サービス応答劣化が続く場合は、Always Free 枠内での `2 OCPU / 12 GB RAM` への増強または専用 VM 分離を検討します。

### VictoriaMetrics

- シングルノード VictoriaMetrics を Compose で実行します。
- 永続データは `/srv/monitoring/vmdata` に置きます。
- 保持期間は現行と同じ 180日（`-retentionPeriod=180d`）を維持します（2026-12-24 時点の実測定常容量: `big+small` 約 `18.8 GiB` + `indexdb` 約 `3.0 GiB` = 計 `21.8 GiB`、月増約 `3.0〜3.9 GiB/月`、メモリ実測約 `1.3 GiB`。マージ余白込み推奨ディスク `35〜40 GiB`）。
- 1 OCPU / `1536m` 制限下でクエリ競合・メモリスパイクを抑えるため、`-memory.allowedPercent=60`、`-search.maxConcurrentRequests=2`、`-search.maxMemoryPerQuery=256MiB`、`-search.maxWorkersPerQuery=1` を指定します。
- `-dedup.minScrapeInterval=60s` を使い、remote write 再送時の重複を抑えます。
- OCI VM 自身を監視するため、`-promscrape.config` で少なくとも次を scrape します。
  - node-exporter
  - VictoriaMetrics `/metrics`
  - Loki `/metrics`
  - Grafana `/metrics`
- オンプレミス `vmagent` には検証期間中、オンプレミス `vmsingle` と OCI VictoriaMetrics への二重書き込みを設定します。
- `victoria-metrics-k8s-stack` chart（`0.100.1`）で `vmsingle.enabled: true` のまま外部宛先を追加するため、`vmagent.additionalRemoteWrites` を使用します（`helm template` で内部 `vmsingle` 向け URL と並存することを確認済み）。
- `VMAgent` CRD には Prometheus の `queueConfig` はないため、並列数・ディスクバッファ上限は `vmagent.spec.remoteWriteSettings`（`maxDiskUsagePerURL`、`queues` など）で設定します。
- remote write のディスクバッファを設定し、OCI 側の短い停止でサンプルを失わないようにします。Pod 再起動越しに保持する場合は `statefulMode: true` と `statefulStorage`（PVC）を使います。
- カットオーバー後もオンプレミス `vmsingle` は 14日（2週間）保持のローカルバッファとして維持し、Headlamp の Prometheus プラグイン依存（`argocd/k3s/apps/infrastructure/headlamp/vmsingle-discovery-service.yaml`）を満たします。

### Loki と OCI Object Storage

- Loki はモノリシック構成で実行します。
- chunks と TSDB index は OCI Object Storage に置きます。
- ローカルボリューム `/srv/monitoring/lokidata` は WAL、compactor の作業領域、cache に使います。
- Object Storage には専用 bucket を使います。
- Commercial realm の S3 compatibility endpoint は通常次の形式です。実際の namespace とリージョンで確認します。

```text
https://<namespace>.compat.objectstorage.<region>.oraclecloud.com
```

- 認証には Customer Secret Key を使います。専用ユーザーを作り、対象 bucket だけに必要な権限を付与します。
- OCI アカウントは従量課金（PAYG）前提のため、Always Free の 20 GiB 枠超過は問題ありません。
- `s3forcepathstyle: true` を設定し、Loki 3.x（AWS SDK v2）と OCI Object Storage S3 互換 API の相性（checksum ヘッダー等）を固定イメージで実書き込み・読み取り・compactor 削除まで検証します。
- Object Storage のバージョニングはデフォルト無効です。Loki bucket では無効のままにします。
- Lifecycle では少なくとも未完了 multipart upload を削除します。7日を設定します。
- Loki 保持期間は 90日（`2160h`）とします。Loki compactor の保持処理が壊れた場合に備え、120日（90日 + 30日余裕）で object を削除する安全網 Lifecycle ルールを設定します。
- 最初は Standard tier を使います。Infrequent Access への移行は、クエリ頻度と retrieval fee を計測してから判断します。
- `zstd` チャンク圧縮は固定イメージで検証してから有効化します。CPU が問題になる場合は `gzip` に戻します。
- 1 OCPU / `1024m` 制限下での OOM や CPU 占有を防ぐため、クエリ負荷制限を設定します（データ保持期間は `2160h` / 90日のまま、1クエリの最大期間を 7日に制限）。
  - `querier.max_concurrent: 2`
  - `limits_config.max_query_parallelism: 2`、`tsdb_max_query_parallelism: 4`
  - `limits_config.max_query_length: 168h`（7日間）、`query_timeout: 30s`
  - `limits_config.max_entries_limit_per_query: 2000`、`max_query_series: 500`、`split_queries_by_interval: 1h`

### Grafana と HeatWave MySQL

- Grafana の設定 DB には HeatWave MySQL Always Free を使います。
- HeatWave は Grafana の設定 DB専用です。VictoriaMetrics や Loki のデータは保存しません。
- HeatWave Always Free DB system は home region に作成し、private subnet に置きます。
- 監視 VM とは同一 VCN 内で接続し、DB subnet への ingress は監視 VM からの TCP 3306 に限定します。
- HeatWave Always Free の制約を受け入れます。
  - 50 GiB 固定
  - 最新版への自動アップグレード
  - HA / read replica なし
  - 自動バックアップ保持1日
  - manual backup / point-in-time recovery なし
  - SLA なし
- Grafana には `GF_DATABASE_TYPE=mysql`、`GF_DATABASE_HOST`、`GF_DATABASE_NAME`、`GF_DATABASE_USER`、`GF_DATABASE_PASSWORD`、および HeatWave の既定自己署名 CA 要件に合わせた `GF_DATABASE_SSL_MODE=skip-verify`（通信は TLS 暗号化）を設定します。
- 上記制約があるため、日次の logical backup を必須とします。監視 VM 上の systemd timer で日次 1回（例: UTC 18:30 / JST 03:30）に `mysqldump --single-transaction --no-tablespaces --set-gtid-purged=OFF` を gzip 圧縮して取得し、instance principal を使って Loki とは別の Object Storage bucket（例: prefix `backups/grafana-mysql/YYYY-MM-DD.sql.gz`）に保存します。保持期間は 30日（Lifecycle ルールで自動削除）とし、Loki data の Lifecycle とは混ぜません。
- Ubuntu 24.04 には `oci-cli` / `python3-oci` の apt パッケージが無いため、監視 VM 上に `/opt/oci-cli` Python venv を作成して `oci-cli`（Python `oci` SDK 同梱）を導入し、`/usr/local/bin/oci` へ symlink します（`oci_heartbeat` は `oci_heartbeat_python_bin: "/opt/oci-cli/bin/python3"` で参照）。
- Grafana の dashboard、アラートルール、データソース、コンタクトポイントはファイルベース provisioning とし、UI 編集を運用上の正本にしません。
- HeatWave の自動アップグレード後に Grafana が起動し、alert rule を読み込めることを smoke test で確認します。

### nginx とエッジ保護

- Tailscale は使わず、既存の公開 HTTPS を維持します。
- `vm-ingest` / `loki-ingest` は nginx Basic Auth で保護し、htpasswd ファイルはエンドポイント別に分離します（`/etc/nginx/htpasswd-vm`、`/etc/nginx/htpasswd-loki`）。
- `vm-ingest` / `loki-ingest` には `client_max_body_size 16m;`（デフォルト `1m` 以上）を設定し、バッチ送信時の HTTP 413 を防ぎます。
- 高頻度取り込みによるディスク I/O を抑えるため、`vm-ingest` の `/api/v1/write` と `loki-ingest` の `/loki/api/v1/push` では `access_log off;` を設定します（`error_log` と Grafana のアクセスログは維持）。
- Grafana には nginx Basic Auth や OAuth / OIDC を置かず、初期実装では Grafana 自身のログインのみとします（OAuth / OIDC・2FA は後続検討）。

### OCI Monitoring heartbeat

独立アラートは3層で実装します。

#### 第1層: Grafana 内の欠損アラート

詳細な障害切り分けのため、Grafana alerting に欠損ルールを追加します。

```promql
absent_over_time(up{job="node-exporter-vms"}[10m])
absent_over_time(up{job="kube-state-metrics"}[10m])
```

ログ heartbeat を導入する場合は、Loki でも欠損を検知します。

```logql
absent_over_time({job="homelab-heartbeat"}[15m])
```

重要ルールには `noDataState: Alerting` と `execErrState: Alerting` を設定します。`absent_over_time` 自体は欠損時に系列を返しますが、datasource error や query error を silent にしません。

#### 第2層: k3s に依存しないオンプレ heartbeat

- `k3s-router` 上に systemd timer を置き、1分ごとに OCI Monitoring custom metric を投稿します。
- `k3s-router` は NAT gateway であり、既に Ansible 管理対象なので heartbeat 配置先として使います。
- metric namespace は `homelab_monitoring` を候補とし、`oci_` / `oracle_` プレフィックスは使いません。
- オンプレ側は OCI instance principal を使えないため、専用 OCI user / API key / group / policy を使います。権限は custom metric namespace への投稿に限定します。
- absence alarm の検出時間は既存設定済みのため、この実装計画のスコープ外とします。
- オンプレ側の OCI heartbeat も同様に既存設定済みかどうか確認し、未設定分のみ適用します。

#### 第3層: OCI VM / monitoring stack heartbeat

- 監視 VM 上に systemd timer を置き、Grafana、VictoriaMetrics、Loki、HeatWave への疎通が成功した時だけ custom metric を投稿します（certbot 更新は certbot 自身の自動実行に任せ、追加の監視や自動化は行いません）。
- VM 側は可能なら dynamic group と instance principal を使い、長期 API key を避けます。
- absence alarm の検出時間は既存設定済みのため、この実装計画のスコープ外とします。
- この alarm は Grafana 自身や Docker Compose が停止した場合の最終通知経路です。

### OCI Notifications

- Discord Slack 互換 endpoint は利用できないと判断したため、OCI Notifications は **email subscription を設定済み** です。
- OCI Function による relay は初期実装では行いません。

## リポジトリ構成

実装時に追加する予定の構成です。

```text
oci/monitoring/
├── compose.yaml
├── .env.example
├── .env.tpl
├── loki/
│   └── loki-config.yaml
├── victoriametrics/
│   └── scrape.yaml
├── grafana/
│   ├── provisioning/
│   │   ├── datasources/
│   │   ├── dashboards/
│   │   └── alerting/
│   └── dashboards/
├── nginx/
│   └── monitoring.conf.example
├── scripts/
│   └── backup-grafana-mysql.sh
├── systemd/
│   ├── monitoring.service
│   ├── grafana-mysql-backup.service
│   └── grafana-mysql-backup.timer
└── ci/
    ├── grafana-provisioning-test.sh
    └── validate.sh

ansible/
├── inventories/
│   └── oci/
│       └── monitoring.yml
├── playbooks/
│   ├── monitoring-oci-bootstrap.yml
│   ├── monitoring-oci-deploy.yml
│   └── oci-heartbeat.yml
└── roles/
    ├── monitoring_oci/
    └── oci_heartbeat/

.github/
├── workflows/
│   ├── monitoring-ci.yml
│   └── monitoring-deploy.yml   # workflow_dispatch のみ（SSH/ユーザー設計完了までガードで無効）
└── renovate.json               # docker-compose マネージャーで oci/monitoring/compose.yaml を対象化
```

`oci/monitoring/` は Compose とアプリケーション設定の正本です。Ansible はこれらを OCI VM の `/opt/monitoring` に配置し、冪等に適用します。VM 上で設定ファイルを直接編集しません。

## 実装フェーズ

### Phase A: リポジトリ実装

目的: クラウドやクラスタを変更せず、実装物と CI validation を作ります。

作業:

1. `oci/monitoring/` の Compose と設定ファイルを作成します。
2. 現在のクラスタ（`monitoring` namespace）で稼働中のイメージ版数と PVC 使用量を基準に固定バージョンを確定しました。2026-12-24 時点の実測値と Compose 採用方針は次のとおりです。
   - 稼働イメージ / Compose 採用版数・healthcheck 方針:
     - `victoriametrics/victoria-metrics:v1.158.0`（`-retentionPeriod=180d`、Compose 内 `wget` healthcheck。オンプレ `vmagent`: `victoriametrics/vmagent:v1.158.0`）
     - `docker.io/grafana/loki:3.7.9`（distroless のため Compose 内 healthcheck なし。systemd `ExecStartPost`・Ansible・第3層 heartbeat から `http://127.0.0.1:3100/ready` を外部確認）
     - `docker.io/grafana/grafana:13.3.2`（クラスタ稼働版は `13.3.2-distroless`。Compose 内 `wget` healthcheck 対応のため非 distroless を採用）
     - `quay.io/prometheus/node-exporter:v1.13.1`（Compose 内 `wget` healthcheck）
   - PVC 実使用量（2026-12-24 時点）:
     - `vmsingle-victoria-metrics-k8s-stack`（40Gi NFS PVC）: `vm_data_size_bytes` 合計 約 21.8 GiB（`big+small` 約 `18.8 GiB` + `indexdb` 約 `3.0 GiB`、月増約 `3.0〜3.9 GiB/月`、メモリ実測 `1287Mi`）
     - `storage-loki-0`（実 PVC 32Gi / manifest 64Gi NFS）: 256Gi NFS プール共有使用量 52.2 GiB
     - `grafana`（1Gi `ssd` PVC）: 約 70.5 MiB
3. 既存 Grafana dashboard と alert rules を provisioning 形式へ移します。dashboard は次の 3 系統を移行対象とします。
   - Git 内カスタム ConfigMap（`argocd/k3s/apps/infrastructure/victoria-metrics/*-dashboard.yaml`）
   - `victoria-metrics-k8s-stack` chart の `defaultDashboardsEnabled: true` で生成されるデフォルトダッシュボード
   - `argocd/k3s/apps/infrastructure/grafana/application.yaml` の `gnetId: 22874`（revision 3）
   また、オンプレミスの `vmsingle` 等を参照する既存アラートルール（`argocd/k3s/apps/infrastructure/grafana/alert-rules/meta.yaml` など）を移行後構成および OCI コンポーネントに合わせて調整します。
4. VictoriaMetrics scrape config を作成します。
5. Ansible inventory / playbook / role を作成します。
6. GitHub Actions CI を作成します。
7. deploy workflow の骨格を作成します。SSH / ユーザー設計が完了するまで本番有効化しません。

完了条件:

- `docker compose config` が成功する
- Loki `-verify-config` が成功する
- Grafana provisioning smoke test が成功する
- dashboard JSON と alert provisioning YAML が検証できる
- `LC_ALL=C.UTF-8` 環境で Ansible lint / syntax check が成功する
- クラウド、DNS、クラスタ状態が変わっていない

### Phase B: OCI リソース準備

目的: アプリケーションを置く前に OCI 側の依存関係を作ります。具体的な手順とコピペ用 SQL / IAM ポリシーは [monitoring-phase-b-runbook.ja.md](monitoring-phase-b-runbook.ja.md) を参照してください。

作業:

1. OCI home region、VCN、public subnet、private subnet、NSG を確認します。
2. HeatWave Always Free DB system を private subnet に作成します。
3. Grafana 用 database / user を作成します。
4. Object Storage bucket を 2 つ（Loki 用・Grafana バックアップ用）作成し、それぞれの Lifecycle を設定します。
5. Customer Secret Key、専用ユーザー、IAM policy、および監視 VM 用 Dynamic Group / Instance Principal ポリシーを作成します。
6. 既存の OCI Notifications topic（email subscription 設定済み）が Active でテスト通知を受け取れることを確認します。
7. 既存の absence alarm の compartment OCID、metric namespace（`homelab_monitoring` 候補）、metric name、Notification topic との整合を確認します。
8. DNS レコード（`grafana.lapis-dev.work`、`vm-ingest.lapis-dev.work`、`loki-ingest.lapis-dev.work`）が OCI public IP を指していることを確認します（Cloudflare DNS 利用時は DNS only 推奨）。
9. 監視 VM のディスク容量・`/srv/monitoring/lokidata`（UID `10001:10001`）・手動 zram（2〜3 GB、`lz4`）・`/opt/oci-cli` venv・Docker / nginx / certbot / chrony / systemd 前提を整えます。
10. [verify-phase-b.sh](../oci/monitoring/scripts/verify-phase-b.sh) を監視 VM 上で実行し、ホスト前提・DNS・HeatWave・Object Storage 疎通を確認します。

完了条件:

- 監視 VM から HeatWave へ TCP 3306 で接続でき、`mysqldump --no-tablespaces` が通る
- Object Storage（Loki bucket）にテスト object を書き込み、読み取り、削除できる（Loki 固定イメージからの S3 互換書き込み・読み取り・compactor 削除は Phase C で確認する）
- 既存 Notifications topic（email）と absence alarm の整合確認が完了している
- DNS と certbot HTTP-01 の前提が成立している
- `verify-phase-b.sh` で `FAIL=0` である

### Phase C: 空スタック起動

目的: データ経路を変える前に OCI 側アプリケーションを健全化します。

作業:

1. Ansible bootstrap を実行します。
2. `/opt/monitoring` に Compose 設定を配置します。
3. Ansible デプロイ時に 1Password から `.env` と Grafana admin secret を生成・配置します（起動時の `systemd ExecStartPre` で `op inject` はしません）。
4. monitoring systemd unit を有効化します。
5. `docker compose up -d --wait` で起動します。
6. nginx server block と証明書を有効化します。

完了条件:

- 全コンテナが healthy である
- Grafana `/api/health` が成功する
- VictoriaMetrics health endpoint が成功する
- Loki `/ready` が成功する
- Grafana が HeatWave に接続できる
- Loki 固定イメージから OCI Object Storage への書き込み・読み取り・compactor 削除疎通が確認できる
- Grafana の datasource、dashboard、alert rule、contact point が読み込まれる

### Phase D: メトリクス二重書き込み

目的: オンプレミス `vmsingle` を残したまま OCI VictoriaMetrics へ複製します。

作業:

1. オンプレミス側に remote write 用 Secret を作成します。
2. `vmagent` に OCI 向け remote write を追加します。
3. remote write のディスクバッファを設定します。
4. Argo CD 経由で適用します。
5. OCI VictoriaMetrics にサンプルが届くことを確認します。

完了条件:

- OCI 側で `up` と主要系列をクエリできる
- 系列数とサンプルレートがオンプレミス側と近い
- remote write queue / drop / retry が異常でない
- オンプレミス `vmsingle` が継続している

### Phase E: ログ二重書き込み

目的: オンプレミス Loki を残したまま OCI Loki へ複製します。

作業:

1. k8s Fluent Bit DaemonSet に `Match kube.*` と `Match host.*`（k3s ノードの journald）の両方の OCI 向け Loki output を追加します。
2. Ansible 管理の VM Fluent Bit にも OCI 向け output を追加します。
3. Fluent Bit 設定は `[SERVICE]` に `storage.path`、`[INPUT]` に `storage.type filesystem`、`[OUTPUT]` に `storage.total_limit_size` を配置します。k8s DaemonSet ではバッファ用ボリューム（`emptyDir` または `hostPath`）をマウントし、メモリ上限（現行 `128Mi`）を見直します。
4. OCI Loki にログが届くことを確認します。
5. Object Storage に chunk / index が作られることを確認します。

完了条件:

- OCI Loki で container / journald ログをクエリできる
- ラベルがオンプレミス側と揃っている
- Fluent Bit buffer が増え続けない
- Object Storage の object 数と容量が想定内である

### Phase F: heartbeat とアラート検証

目的: 独立アラートが実際に機能することを確認します。

作業:

1. `k3s-router` heartbeat timer を有効化します。
2. OCI VM heartbeat timer を有効化します。
3. OCI Monitoring に custom metric が見えることを確認します。
4. heartbeat を意図的に停止し、absence alarm が発火することを確認します。
5. Grafana の `absent_over_time` ルールを追加します。
6. Discord または email へ通知が届くことを確認します。
7. OCI 側アラートはこの時点まで `isPaused: true` を維持します。

完了条件:

- オンプレ heartbeat 停止で通知される
- OCI monitoring stack heartbeat 停止で通知される
- k3s / vmagent 停止時に Grafana 側でも欠損ルールが発火する
- 通知が二重化していない

### Phase G: Grafana とアラート切り替え

目的: アラートプレーンを OCI へ移します。

作業:

1. OCI Grafana の dashboard / alert rule / datasource を最終確認します。
2. OCI 側アラートを `isPaused: false` にします。
3. オンプレミス側 Discord contact point を無効化するか、ルールを停止します。
4. 本番 Grafana ホスト名を OCI nginx 経由で公開します。DNS 変更が必要な場合は旧値を記録してから変更します。
5. テストアラートを送り、通知を確認します。
6. オンプレミス Grafana は読み取り専用のロールバック先として残します。

完了条件:

- OCI Grafana が本番入口になっている
- 通知が OCI 側だけから届く
- 24時間以上 dashboard / alert evaluation / ingestion が安定している

### Phase H: 並走と撤去

目的: 安定後にオンプレミス側を段階的に削減します。

作業:

1. 2〜4週間並走します。
2. Fluent Bit からオンプレミス Loki output を削除します。
3. オンプレミス `vmsingle` の保持期間を 14日（2週間）のローカルバッファへ縮小して維持します（Headlamp の Prometheus プラグイン依存も維持するため、`vmsingle` と `headlamp-vmsingle` は削除しません）。
4. `grafana` と `loki` を Argo CD から削除します。
5. 必要がなくなった LoadBalancer、NodePort、router proxy を削除します。
6. バックアップ後に PVC / PV を削除します。
7. `docs/repository-guide.md`、`monitoring-stack*.md`、この実装計画を更新します。

完了条件:

- オンプレミス側の不要な監視リソースが削除済みである
- OCI 側だけでメトリクス、ログ、ダッシュボード、アラートが成立している
- ドキュメントが実状態と一致している

## ロールバック方針

### Phase D / E のロールバック

- OCI 向け remote write を削除します。
- OCI 向け Loki output を削除します。
- オンプレミス側は継続しているためデータを失いません。

### Phase G のロールバック

1. DNS を変更した場合は元に戻します。
2. OCI 側アラートを pause します。
3. オンプレミス側通知を再有効化します。
4. OCI 向け remote write / Loki output を必要に応じて残すか削除します。
5. 調査のため OCI VM はすぐ削除しません。

### OCI スタックのロールバック

- デプロイ前に前回 revision と `docker compose config` の出力を保存します。
- 失敗時は前回 revision を再適用して `docker compose up -d --wait` を実行します。
- Grafana DB は Object Storage の logical backup から復元します。

## 検証コマンド

実装時に使う基本コマンドです。実行時の working directory を明記します。

### Ansible

```bash
cd ansible
LC_ALL=C.UTF-8 make install-lint
LC_ALL=C.UTF-8 make install-requirements
LC_ALL=C.UTF-8 make check
```

### Argo CD manifests

Argo CD 側を変更した場合のみ実行します。

```bash
cd argocd
make check
```

### Compose

```bash
cd oci/monitoring
cp .env.example ci/test.env
docker compose --env-file ci/test.env -f compose.yaml config -q
```

### Loki

```bash
docker run --rm \
  -v "$PWD/oci/monitoring/loki:/etc/loki:ro" \
  grafana/loki:<pin> \
  -config.file=/etc/loki/loki-config.yaml -verify-config
```

### Grafana provisioning

```bash
./oci/monitoring/ci/grafana-provisioning-test.sh
```

## セキュリティとシークレット

- `.env`、生成した secret、kubeconfig、API key、Customer Secret Key をコミットしません。
- `.env.tpl` には `op://` 参照だけを書きます。
- `.env` とシークレットは VM 起動時の `systemd ExecStartPre` ではなく、Ansible デプロイ時に生成・配置します。
- 1Password には少なくとも次を登録します。
  - OCI Object Storage Customer Secret Key
  - Grafana admin password
  - Grafana DB password
  - Discord webhook URL
  - nginx ingestion credentials
  - OCI heartbeat credential
- Object Storage key は対象 bucket に限定します。
- heartbeat 用 OCI credential は custom metric namespace への投稿に限定します。
- Ansible task で secret を扱う箇所には `no_log: true` を付けます。
- GitHub Actions のログに secret や展開済み `.env` を出力しません。
- SSH / ユーザー設計は後続タスクですが、本番 deploy workflow を有効化する前に必須とします。

## 未決定事項

- SSH hardening と新規 deploy ユーザーの具体実装（接続方式は SSH、GitHub Actions 用に新規ユーザーを作成する方針まで確定。`sshd` / sudoers / forced command / host key pinning は後続タスク）

## 実装開始時の最初の作業

この計画の承認後、最初に行う実装は次の順序とします。

1. 現在のイメージ / chart 版数と PVC 使用量を記録する
2. `oci/monitoring/` の雛形を作成する
3. Ansible inventory / playbook / role の雛形を作成する
4. CI validation を作成する
5. クラスタや OCI を変更せずに検証だけ通す

これらの実装を始める場合は、変更内容を確認してから別途承認します。
