# AWS サプライチェーン攻撃デモ — 漏洩キーによるリスク確認

> **教育目的のみ。実際の攻撃には使用しないこと。**

## 概要

[demo-npm-supply-chain](https://github.com/st-hisatoshi-2973/demo-npm-supply-chain) で AWS アクセスキーが漏洩したとき、どのようなリスクがあるかを確認し、CloudTrail を用いた検知までを一通り体験するデモです。

**シナリオ**

1. [前提] npm サプライチェーン攻撃で `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` が漏洩する
2. [リスク] 漏洩したキーで STS を呼び出すと「有効なキーか」「どのアカウントのキーか」が判明する
3. [リスク] そのキーで S3 バケットを列挙し、ファイルを取得できる
4. [検知] 一連の操作が CloudTrail に記録され、EventBridge → Lambda → Slack で通知される

> **注意:** ステップ 1 の npm サプライチェーン攻撃の再現は [demo-npm-supply-chain](https://github.com/st-hisatoshi-2973/demo-npm-supply-chain) で行います。本デモはキー漏洩後のリスク確認（ステップ 2 以降）に焦点を当てており、ステップ 1 は省略しています。

```
[被害者アプリ]
  └─ npm install → postinstall が AWS キーを HTTP POST 
        ↓ 
  [外部サーバー（デモ用）] ← demo-npm-supply-chain で再現
        │
  漏洩キーで AWS API を呼び出せる ← 本デモの範囲
  ├─ sts get-caller-identity    → アカウント確認
  ├─ s3 list-objects            → バケット内容確認
  └─ s3 get-object              → ファイル取得
        ↓ CloudTrail が記録
  EventBridge → Lambda → Slack 通知
```

---

## 前提条件

> **警告:** 本デモでは漏洩した想定のキーを使って実際の AWS リソースにアクセスします。**実際に運用しているAWSアカウントは使用しないでください。** デモ専用のアカウントを作成して実行してください。

- Terraform がインストールされていること
- AWS CLI がインストールされていること
- `terraform-demo` プロファイルが `~/.aws/credentials` に設定されていること
- S3 バケットと IAM ユーザーを作成できる権限が必要 `sample-policy.json` を参照

---

## Step 1: Terraform で AWS 環境を構築する

Terraform は以下のリソースを作成します。

| リソース | 内容 |
|---|---|
| `aws_s3_bucket` (demo) | デモ用バケット |
| `aws_s3_object` | `dummy-customer-data.txt`（ダミーの顧客データ） |
| `aws_iam_user` | `demo-leaked-key-user`（漏洩を想定したユーザー） |
| `aws_iam_access_key` | 上記ユーザーのアクセスキー |
| `aws_iam_user_policy` | `sts:GetCallerIdentity` + `s3:ListBucket` + `s3:GetObject` のみ許可 |
| `aws_s3_bucket` (cloudtrail) | CloudTrail ログ保存用バケット |
| `aws_cloudtrail` | デモバケットへの API 呼び出しを記録 |
| `aws_cloudwatch_event_rule` | `demo-leaked-key-user` による操作を EventBridge で検知 |
| `aws_lambda_function` | 検知時に Slack へ通知（`slack_webhook_url` 未指定時はスキップ） |
| `aws_iam_role` | Lambda 実行ロール |

> **注意:** CloudTrail・Lambda の IAM ポリシーはデモのため広めに設定しています（CloudWatch Logs への書き込みを `Resource: "*"` で許可）。実際の環境では対象リソースを限定したポリシーを設定してください。

```bash
cd terraform

# 初期化（初回のみ）
terraform init

# バケット名を指定して構築（Slack 通知なし）
terraform apply -var="bucket_name=demo-supply-chain-<ランダム文字列>"

# Slack 通知あり（Webhook URL を指定）
terraform apply \
  -var="bucket_name=demo-supply-chain-<ランダム文字列>" \
  -var="slack_webhook_url=https://hooks.slack.com/services/..."
```

`apply` 完了後、漏洩キーとバケット名を確認します。

```bash
# アクセスキー ID（平文で表示）
terraform output demo_access_key_id

# シークレットアクセスキー（sensitive のため -raw が必要）
terraform output -raw demo_secret_access_key

# バケット名
terraform output demo_bucket_name
```

---

## Step 2: 漏洩したキーで STS を呼び出す

### キーの設定

漏洩キーを AWS CLI で使用するには、環境変数に直接セットする方法とプロファイルとして登録する方法があります。

**環境変数にセット（一時的）**

```bash
export AWS_ACCESS_KEY_ID=<漏洩したキー>
export AWS_SECRET_ACCESS_KEY=<漏洩したシークレット>
```

**プロファイルとして登録（永続・複数キーの管理に便利）**

```bash
aws configure --profile leaked-key
# AWS Access Key ID [None]: <漏洩したキー>
# AWS Secret Access Key [None]: <漏洩したシークレット>
# Default region name [None]: ap-northeast-1
# Default output format [None]: json
```

プロファイルを使う場合は、以降のコマンドに `--profile leaked-key` を追加します。

### キーの有効性とアカウント情報を確認

`sts get-caller-identity` でキーが有効かどうか、どのアカウントに紐付いているかを確認します。

```bash
# 環境変数の場合
aws sts get-caller-identity

# プロファイルの場合
aws sts get-caller-identity --profile leaked-key
```

**出力例**

```json
{
    "UserId": "AIDAIOSFODNN7EXAMPLE",
    "Account": "123456789012",
    "Arn": "arn:aws:iam::123456789012:user/demo-leaked-key-user"
}
```

`Account` フィールドで AWS アカウント ID が、`Arn` でユーザー名が判明します。
これをもとに、そのキーで何ができるかの範囲が絞り込まれます。

---

## Step 3: S3 からファイルを取得する

バケット名はアプリのコードや設定ファイルから読み取れる場合があります。
このデモでは Terraform の output で確認済みの値を使います。

### バケット内のオブジェクトを一覧表示

```bash
# 環境変数の場合
aws s3 ls s3://demo-supply-chain-<ランダム文字列>

# プロファイルの場合
aws s3 ls s3://demo-supply-chain-<ランダム文字列> --profile leaked-key
```

**出力例**

```
2026-04-24 12:00:00 72 dummy-customer-data.txt
```

### ファイルを取得

```bash
# 環境変数の場合
aws s3 cp s3://demo-supply-chain-<ランダム文字列>/dummy-customer-data.txt ./stolen-file.txt

# プロファイルの場合
aws s3 cp s3://demo-supply-chain-<ランダム文字列>/dummy-customer-data.txt ./stolen-file.txt --profile leaked-key

cat stolen-file.txt
```

**出力例**

```
This is dummy data for security training.
No real customer data is included.
```

> **注意:** 実際の環境ではさらに多くのシークレットが同時に漏洩している可能性があります。取得できるデータはこのファイルに限りません。

---

## Step 4: 検知 — Slack 通知を確認する

`slack_webhook_url` を指定して構築した場合、Step 2〜3 の各操作が CloudTrail に記録され、EventBridge → Lambda を経由して Slack に通知が届きます。

※ CloudTrail のログ反映には数十秒〜数分程度の遅延が発生する場合があります。

**通知例**

```
🚨 AWS leaked key demo alert

User:      demo-leaked-key-user
Event:     GetObject
Source IP: xxx.xxx.xxx.xxx
Region:    ap-northeast-1
Time:      2026-04-24T12:00:00Z
UserAgent: aws-cli/2.x
```

---

## 後片付け

```bash
# 環境変数をクリア（環境変数を使った場合）
unset AWS_ACCESS_KEY_ID
unset AWS_SECRET_ACCESS_KEY

# Terraform リソースを削除
cd terraform
terraform destroy -var="bucket_name=<作成時と同じバケット名>"
```

プロファイルを作成した場合は、`~/.aws/credentials` の `[leaked-key]` セクションと `~/.aws/config` の `[profile leaked-key]` セクションを手動で削除してください。

---

## このデモが示すリスク

| リスク | 内容 |
|---|---|
| キーの有効性確認が容易 | `sts get-caller-identity` は全 IAM ユーザーに対してデフォルトで許可されており、キーの有効性を一発で確認できる |
| 権限の範囲が即座に判明 | ARN からアカウント ID・ユーザー名が露出し、そのキーで何ができるかの範囲が絞り込まれる |
| アプリ起動前に漏洩完了 | `npm install` の時点で漏洩が完了するため、アプリのログには痕跡が残らない |
| 最小権限でも被害が発生 | このデモの IAM ポリシーは `s3:GetObject` のみだが、実際には他のシークレットも同時に漏洩しうる |

このデモの `sts get-caller-identity` → `s3 ls` → `s3 cp` の一連の操作は、漏洩キーを手にした際に「**誰のキーか**（アカウント・ユーザー）」「**何にアクセスできるか**（バケット・オブジェクト一覧）」「**どこまで取得できるか**（実際のファイル取得）」を順に確認する流れを表しています。

---

## 対策

| 対策 | 内容 |
|---|---|
| AWS キーをソースコード・`.env` に書かない | IAM Roles for EC2 / ECS Task Role / GitHub Actions OIDC など短期認証に切り替える |
| 漏洩検知 | AWS CloudTrail でキーの使用を監視し、普段と異なる IP やリージョンからの呼び出しをアラートする。本デモでは CloudTrail → EventBridge → Lambda → Slack の構成で確認できる（`slack_webhook_url` を指定して `terraform apply`）。<br>**通知例:** `User: demo-leaked-key-user / Event: GetObject / Source IP: xxx.xxx.xxx.xxx` |
| キーのローテーション | 不審を感じたら即座に無効化 (`aws iam delete-access-key`) してローテーションする |
| npm サプライチェーン対策 | [demo-npm-supply-chain](https://github.com/st-hisatoshi-2973/demo-npm-supply-chain) の対策セクションを参照 |
