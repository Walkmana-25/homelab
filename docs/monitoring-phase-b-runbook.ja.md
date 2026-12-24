# 監視スタック OCI 移行 Phase B 準備ランブック

最終確認: 2026-12-24

正本ドキュメント: [monitoring-stack-implementation.ja.md](monitoring-stack-implementation.ja.md)

このランブックは、Phase C（空スタック起動）に進む前に OCI Console・DNS・OCI VM 上で実施する **Phase B（OCI リソース準備とホスト前提整備）** の実作業手順をまとめたものです。ローカル検証用ではなく、ユーザーが OCI 管理コンソールおよび対象 VM の SSH セッション上で上から順に実行します。

---

## 1. 前提と構成サマリ

| 項目 | 設定値 / 方針 |
| --- | --- |
| 対象 VM | 既存サービス同居の `VM.Standard.A1.Flex`（1 OCPU / 6 GB RAM、既存メモリ使用量 1.6 GB、`aarch64` / Ubuntu 24.04） |
| zram 方針 | 手動設定（Ansible 管理外）。推奨 **2〜3 GB・`lz4`**（一時スパイクの OOM 保険） |
| 公開 FQDN | `grafana.lapis-dev.work` / `vm-ingest.lapis-dev.work` / `loki-ingest.lapis-dev.work` |
| Object Storage | **2 バケット分離**（Loki 用と Grafana MySQL バックアップ用） |
| Grafana DB | OCI HeatWave MySQL Always Free（同一 VCN の private subnet） |
| TLS（HeatWave） | `GF_DATABASE_SSL_MODE=skip-verify`（HeatWave 既定の自己署名 CA に対応、通信自体は TLS 暗号化） |
| 監視スタック保持期間 | VictoriaMetrics `180d`（定常約 `21.8 GiB`、余白込み推奨 `35〜40 GiB`）、Loki `90d`（`2160h`） |

---

## 2. OCI ネットワーク確認

OCI Console でホームリージョン・VCN・サブネット・NSG / Security List を確認します。

- **Home Region**: Always Free の HeatWave MySQL および Object Storage を配置するリージョン（例: `ap-tokyo-1`）を確認します。
- **VCN / Subnet**:
  - 監視 VM: Public Subnet（パブリック IP 割り当て済み）
  - HeatWave MySQL: 同一 VCN 内の **Private Subnet**
- **Ingress ルール（NSG または Security List）**:
  - **監視 VM 向け**:
    - TCP `80`, `443` ← `0.0.0.0/0`（Let's Encrypt HTTP-01 および HTTPS 公開）
    - TCP `22` ← 管理者 IP / CIDR のみ（既存ルールを確認）
  - **HeatWave MySQL 向け**:
    - TCP `3306` ← **監視 VM のプライベート IP（`/32`）のみ**
- **Egress ルール**:
  - 監視 VM から OCI Object Storage、OCI Monitoring（`telemetry-ingestion.<region>.oraclecloud.com`）、Let's Encrypt、コンテナレジストリ（Docker Hub / `quay.io`）へ TCP `443` 到達可能であること。
  - 同一 VCN 内の HeatWave プライベート IP へ TCP `3306` 到達可能であること。

---

## 3. HeatWave MySQL Always Free 作成と Grafana DB/ユーザー初期化

Always Free の制約（50 GiB 固定、自動アップグレード、HA/PITR なし、自動バックアップ 1 日のみ）を前提に、Grafana 設定 DB 専用として作成します。

1. OCI Console → **Databases** → **HeatWave** → **DB systems** → **Create DB system**。
   - **Always Free**（`MySQL.Free`）を選択。
   - VCN / Subnet: 監視 VM と同一 VCN の **Private Subnet** を選択。
   - Administrator ユーザー名・パスワードを設定し、**1Password** に保管。
   - 作成完了後、**Endpoint IP（プライベート IP）** とポート `3306` を控える。
2. 監視 VM から管理者ユーザーで接続し、Grafana 専用 DB と最小権限ユーザーを作成します。
   `<vm-private-ip>` には監視 VM のプライベート IP、`<strong-password>` には 1Password で生成したパスワードを入れてください。

```sql
CREATE DATABASE IF NOT EXISTS grafana
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;

CREATE USER IF NOT EXISTS 'grafana'@'<vm-private-ip>'
  IDENTIFIED BY '<strong-password>';

GRANT ALL PRIVILEGES ON grafana.* TO 'grafana'@'<vm-private-ip>';

FLUSH PRIVILEGES;
```

> **TLS と `mysqldump` に関する注意**
> - HeatWave は既定で独自自己署名 CA 証明書を使用するため、`.env` / `compose.yaml` の既定値は `GF_DATABASE_SSL_MODE=skip-verify` に設定済みです（通信は TLS 暗号化されます）。CA 証明書を明示検証したい場合は OCI Console から CA 証明書を取得してマウントし、`GF_DATABASE_SSL_MODE=true` と `GF_DATABASE_CA_CERT_PATH` を併用してください。
> - `GRANT ALL PRIVILEGES ON grafana.*` のみでは `PROCESS` 権限を持たないため、`backup-grafana-mysql.sh` と `verify-phase-b.sh` は `--no-tablespaces` を付与してダンプします。

---

## 4. OCI Object Storage バケット作成（2 バケット分離）と Lifecycle

Loki データと Grafana 日次バックアップは Lifecycle と IAM 権限を完全に分離するため、**別バケット**として作成します。

OCI Console で **Object Storage namespace** を控えておきます。S3 互換エンドポイントは次の形式です。

```text
https://<namespace>.compat.objectstorage.<region>.oraclecloud.com
```

### 4.1 Loki 用バケット（例: `homelab-loki`）

- **Storage Tier**: `Standard`
- **Object Versioning**: **Disabled（無効）**
- **Lifecycle Policy ルール（2 本）**:
  1. 未完了マルチパートアップロード削除: **Abort Multipart Uploads** — `7` days
  2. compactor 故障時の安全網: **Delete** objects — `120` days（Loki 保持期間 `90d` + `30d` 余裕）

### 4.2 Grafana MySQL バックアップ用バケット（例: `homelab-grafana-backups`）

- **Storage Tier**: `Standard`
- **Object Versioning**: **Disabled（無効）**
- **Lifecycle Policy ルール（1 本）**:
  1. 古いバックアップ自動削除: **Delete** objects（必要に応じて Prefix `backups/grafana-mysql/` を指定）— `30` days

---

## 5. IAM 最小権限設計（コピペ用ポリシー）

`<compartment>`、`<loki-group>`、`<loki-bucket>`、`<monitoring-vm-dg>`、`<backup-bucket>`、`<monitoring-vm-ocid>` を実際の値に置き換えてください。

> **Identity Domains 利用時の注意**
> Default 以外の Identity Domain にグループを作成した場合は、ポリシーのグループ名を `'<DomainName>'/'<GroupName>'` 形式で記述してください。

### 5.1 Loki 用 IAM ユーザー / グループ / Customer Secret Key

1. Loki 専用 IAM ユーザー（例: `loki-s3-writer`）とグループ（例: `loki-object-storage`）を作成し、ユーザーをグループに所属させる。
2. 対象ユーザーの詳細画面 → **Customer secret keys** → **Generate secret key**。
   - **Secret Key** と **Access Key** は発行直後に 1Password へ保存する（Secret Key は再表示不可）。
3. 次の IAM Policy を作成する（Loki バケット限定）。

```text
Allow group <loki-group> to read buckets in compartment <compartment>
Allow group <loki-group> to manage objects in compartment <compartment> where target.bucket.name = '<loki-bucket>'
```

### 5.2 監視 VM 用 Dynamic Group / Instance Principal

監視 VM 上の Grafana バックアップと第 3 層 heartbeat は長期 API キーを持たず **Instance Principal** で認証します。

1. **Dynamic Group**（例: `monitoring-vm-dg`）を作成し、Matching Rule に監視 VM の OCID を指定する。

```text
Any {instance.id = '<monitoring-vm-ocid>'}
```

2. 次の IAM Policy を作成する。
   バックアップバケットは `OBJECT_CREATE` と `OBJECT_OVERWRITE` のみを許可し（`OBJECT_DELETE` は不許可）、パーサーエラーを避けるため `all { ... }` 内に `any` をネストせず 2 文に分けて記述します。

```text
Allow dynamic-group <monitoring-vm-dg> to manage objects in compartment <compartment> where all {target.bucket.name = '<backup-bucket>', request.permission = 'OBJECT_CREATE'}
Allow dynamic-group <monitoring-vm-dg> to manage objects in compartment <compartment> where all {target.bucket.name = '<backup-bucket>', request.permission = 'OBJECT_OVERWRITE'}
Allow dynamic-group <monitoring-vm-dg> to use metrics in compartment <compartment> where target.metrics.namespace = 'homelab_monitoring'
```

---

## 6. 既存 OCI Notifications / Absence Alarm の整合確認

Notifications（email subscription）と absence alarm は作成済みのため、新規作成せず以下の整合性だけ確認します。

1. **Notifications Topic**:
   - email subscription が **Active** であり、テスト通知を受信できることを確認。
2. **Absence Alarm**:
   - **Compartment OCID** を控える（`oci_heartbeat_compartment_ocid` に使用）。
   - **Metric Namespace**: リポジトリ既定は `homelab_monitoring`（`oci_` / `oracle_` プレフィックス不可）。既存アラームが別 namespace を参照している場合は、Phase F 前にどちらへ揃えるか記録する。
   - **Metric Name**: オンプレ側は `homelab_heartbeat`、OCI 監視 VM 側は `monitoring_stack_heartbeat`。
   - **Dimensions**: `source`（`inventory_hostname` 既定）。
   - **Notification Topic**: email subscription 付きの既存 topic に紐づいていることを確認。

---

## 7. DNS レコード設定

`lapis-dev.work` の DNS に、監視 VM のパブリック IP を指す A レコードを作成します。

| ホスト名 | レコード種別 | 値 | Cloudflare Proxy 設定 |
| --- | --- | --- | --- |
| `grafana.lapis-dev.work` | `A` | `<oci-vm-public-ip>` | **DNS only（灰色雲）推奨** |
| `vm-ingest.lapis-dev.work` | `A` | `<oci-vm-public-ip>` | **DNS only（灰色雲）必須推奨** |
| `loki-ingest.lapis-dev.work` | `A` | `<oci-vm-public-ip>` | **DNS only（灰色雲）必須推奨** |

- **Cloudflare DNS を利用している場合の注意**: `certbot` の HTTP-01 チャレンジおよび `vm-ingest` / `loki-ingest`（`client_max_body_size 16m` のバッチ送信）が Cloudflare Proxy の影響を受けないよう、**DNS only（灰色雲）** に設定してください。
- 既存の `grafana-k8s.lapis-dev.work`（Cloudflare Tunnel 経由）は **Phase G の切り替えまで変更しません**。

---

## 8. OCI VM 実機の事前整備（同居サービス無停止）

監視 VM に SSH ログインして実施します。既存サービス（メモリ使用量 1.6 GB）および `/etc/docker/daemon.json` は変更・再起動しません。

### 8.1 ディスク容量確認・マウント・ディレクトリ準備

```bash
lsblk -f
df -h
```

VictoriaMetrics 180 日保持は定常約 `21.8 GiB`（マージ余白込み推奨 **`35〜40 GiB`**）を使用します。ブートボリュームに余裕がない場合は専用 Block Volume をアタッチしてマウントします。

専用ボリュームを新規フォーマット・マウントする例（デバイス名 `/dev/sdb` は `lsblk` で確認してください）:

```bash
# 例: /dev/sdb を ext4 で初期化する場合（既存データが無いことを必ず確認）
sudo mkfs.ext4 -L monitoring-data /dev/sdb
sudo mkdir -p /srv/monitoring
UUID="$(sudo blkid -s UUID -o value /dev/sdb)"
echo "UUID=${UUID} /srv/monitoring ext4 defaults,nofail 0 2" | sudo tee -a /etc/fstab
sudo mount -a
```

ディレクトリと所有者を作成します（`grafana/loki:3.7.9` は **UID `10001`** で動作します）:

```bash
sudo mkdir -p /srv/monitoring/vmdata /srv/monitoring/lokidata
sudo chown 10001:10001 /srv/monitoring/lokidata
sudo chmod 0750 /srv/monitoring/lokidata
```

### 8.2 手動 zram 設定（推奨 2〜3 GB / `lz4`）

ホスト全体設定のため Ansible 管理外とし、手動で有効化します。

```bash
sudo apt-get update
sudo apt-get install -y systemd-zram-generator

sudo tee /etc/systemd/zram-generator.conf >/dev/null <<'EOF'
[zram0]
zram-size = 2560
compression-algorithm = lz4
swap-priority = 100
EOF

sudo systemctl daemon-reload
sudo systemctl start systemd-zram-setup@zram0.service
zramctl
swapon --show
```

### 8.3 `/opt/oci-cli` Python venv の導入（Ubuntu 24.04）

Ubuntu 24.04 には `oci-cli` / `python3-oci` の apt パッケージが存在しないため、専用 venv に導入します。

```bash
sudo apt-get update
sudo apt-get install -y python3-venv
sudo python3 -m venv /opt/oci-cli
sudo /opt/oci-cli/bin/pip install --upgrade pip setuptools wheel
sudo /opt/oci-cli/bin/pip install oci-cli
sudo ln -sf /opt/oci-cli/bin/oci /usr/local/bin/oci

# 動作確認（Instance Principal が通ることも確認）
oci --version
oci os ns get --auth instance_principal
/opt/oci-cli/bin/python3 -c 'import oci; print("oci sdk ok")'
```

> **Ansible 連携メモ**: OCI VM 上の `oci_heartbeat` ロールを適用する際は、変数 `oci_heartbeat_python_bin: "/opt/oci-cli/bin/python3"` を指定します。

### 8.4 既存サービスの無停止確認

```bash
docker --version
docker compose version
sudo ls -l /etc/docker/daemon.json || true
sudo nginx -t
certbot --version
systemctl is-active chrony docker nginx
```

`ansible/roles/monitoring_oci` では `monitoring_oci_configure_docker_daemon: false` が既定値のため、既存 `/etc/docker/daemon.json` は上書きされず Docker も再起動されません。

---

## 9. 1Password 登録チェックリストと Phase B 完了確認

### 9.1 1Password 登録項目と `.env.tpl` 対応表

[oci/monitoring/.env.tpl](../oci/monitoring/.env.tpl) の参照先と対応させて 1Password に登録します。

| 項目 | 1Password 参照 / 用途 | 備考 |
| --- | --- | --- |
| HeatWave `grafana` DB パスワード | `op://Homelab/grafana-database/password` → `GF_DATABASE_PASSWORD` | Step 3 で設定 |
| Discord webhook URL | `op://Homelab/discord-alerts-webhook/url` → `DISCORD_WEBHOOK_URL` | 既存 Grafana の Webhook |
| Loki 用 Customer Secret Key (ID) | `op://Homelab/oci-object-storage-customer-secret-key/access-key-id` → `OCI_S3_ACCESS_KEY_ID` | Step 5.1 で発行 |
| Loki 用 Customer Secret Key (Secret) | `op://Homelab/oci-object-storage-customer-secret-key/secret-access-key` → `OCI_S3_SECRET_ACCESS_KEY` | Step 5.1 で発行 |
| Grafana admin パスワード | Ansible 展開（`monitoring_oci_grafana_admin_password`） | UID `472`・`0400` で配置 |
| nginx Basic Auth (`vm-ingest`) | Ansible 展開（`monitoring_oci_htpasswd_vm_password`） | `/etc/nginx/htpasswd-vm` |
| nginx Basic Auth (`loki-ingest`) | Ansible 展開（`monitoring_oci_htpasswd_loki_password`） | `/etc/nginx/htpasswd-loki` |
| オンプレ `k3s-router` heartbeat 用 OCI API Key | オンプレ側 `oci_heartbeat` ロール用 | Phase F までに確認 |

あわせて非シークレットの環境変数（`GF_DATABASE_HOST`, `OCI_S3_ENDPOINT`, `OCI_REGION`, `OCI_LOKI_BUCKET`, `OCI_BACKUP_BUCKET`, `OCI_BACKUP_PREFIX`）の確定値をメモし、Phase C の Ansible 変数へ反映できるようにします。

### 9.2 Phase B 完了確認（`verify-phase-b.sh`）

リポジトリ内の [verify-phase-b.sh](../oci/monitoring/scripts/verify-phase-b.sh) を OCI VM に転送（または Phase C の deploy 後 `/opt/monitoring/scripts/verify-phase-b.sh` を利用）して実行します。

```bash
# 1) ホスト前提と DNS だけ先に確認（.env 未配置でも実行可能）
./verify-phase-b.sh --expected-ip <oci-vm-public-ip>

# 2) .env 配置後、HeatWave DB と Loki S3 互換（PUT -> GET -> DELETE）を確認
./verify-phase-b.sh \
  --env-file /opt/monitoring/.env \
  --expected-ip <oci-vm-public-ip> \
  --check-db \
  --check-s3

# 3) Instance Principal でのバックアップバケット PUT 疎通も確認する場合（オプトイン）
./verify-phase-b.sh \
  --env-file /opt/monitoring/.env \
  --expected-ip <oci-vm-public-ip> \
  --all
```

- `--check-s3` のテストオブジェクトは検証終了時に自動削除されます。
- `--check-backup-upload` で書き込む `_phase-b-probe.txt` は最小権限ポリシーで `OBJECT_DELETE` を許可していないため自動削除されません（30 日 Lifecycle で自動削除、または OCI Console から手動削除）。
- **Loki 固定イメージ（`grafana/loki:3.7.9`）自身からの S3 書き込み・読み取り・compactor 削除検証** は、Phase C の空スタック起動時に実施します。
