# Lab 6: Social Media API on Cloud Run (Cloud SQL + GCS + Terraform)

A minimal social-media backend: users log in, get a JWT, upload images, and view the image feed.

```
            HTTPS                    unix socket (/cloudsql/...)
 client ───────────▶ Cloud Run ────────────────────────────────▶ Cloud SQL (Postgres 15)
  curl             (Flask + gunicorn)
                   runs as social-api-sa ─────────────────────────▶ GCS bucket (images, private)
```

| Method | Path           | Auth | Description                                          |
|--------|----------------|------|------------------------------------------------------|
| GET    | `/`            | none | Health check                                         |
| POST   | `/login`       | none | `{"username","password"}` → `{"token"}`              |
| POST   | `/images`      | JWT  | multipart `file=<image>`, optional `caption`         |
| GET    | `/images`      | JWT  | Feed of all images (metadata), newest first          |
| GET    | `/images/<id>` | JWT  | Raw image bytes (the server streams them from GCS)   |

Seeded users (hardcoded, plaintext, **lab only**): `alice / alice123`, `bob / bob123`.

**Schema**
```
users  (id, username UNIQUE, password)
images (id, user_id → users.id, gcs_path, content_type, caption, created_at)
```
The app creates the tables and seed users when it starts.

```
my_lab/
├── app/          app.py, requirements.txt, Dockerfile
├── bootstrap/    one-time stack: the GCS bucket for Terraform state (local state)
├── terraform/    main stack: versions.tf, backend.tf, variables.tf, main.tf, outputs.tf
└── test_api.sh   end-to-end curl test
```

---

## What Terraform creates

| Resource | Why |
|---|---|
| `google_project_service` ×5 | Enables Run, Cloud SQL Admin, Storage, Artifact Registry, IAM |
| Artifact Registry repo `social-app` | Holds the Docker image. (`gcr.io` is deprecated, so this lab uses Artifact Registry.) |
| GCS bucket `<project>-social-media-<rand>` | Private media storage, `force_destroy` so cleanup is easy |
| Cloud SQL `social-db-<rand>` (Postgres 15, `db-f1-micro`) | Database, plus db `social` and user `app` |
| Service account `social-api-sa` | Cloud Run's identity: `cloudsql.client` + `storage.objectAdmin` **on the bucket only** |
| Cloud Run v2 service `social-api` | Mounts the Cloud SQL socket and gets its config from env vars |
| `run.invoker` → `allUsers` | Makes the URL public. The app checks the JWT itself. |

Things to notice compared with the intermediate lab:
- **No JSON key files.** Cloud Run runs as the service account, so `storage.Client()` and the Cloud SQL socket authenticate automatically.
- **Least privilege.** The SA gets object admin on one bucket instead of project-wide `storage.admin`.
- **Cloud SQL connection.** Cloud Run's built-in Cloud SQL integration mounts a Unix socket at `/cloudsql/PROJECT:REGION:INSTANCE`. The DB has no authorized networks, so this IAM-checked path is the only way in. psycopg2 treats a `host` that starts with `/` as a socket directory.

---

## Prerequisites
- A GCP project with billing enabled, plus `gcloud`, `terraform` (≥1.5) and Docker
- `gcloud auth login` and `gcloud auth application-default login` (Terraform uses ADC)

```bash
export PROJECT_ID=cloud-run-lab-516919
export REGION=us-central1
# Bill Terraform's API calls to this project without changing your global gcloud/ADC defaults:
export GOOGLE_CLOUD_QUOTA_PROJECT=$PROJECT_ID

# A brand-new project needs these two before Terraform can manage any other API:
gcloud services enable cloudresourcemanager.googleapis.com serviceusage.googleapis.com --project $PROJECT_ID
```

## Step 0: Bootstrap remote state (once per project)
Terraform state records what exists in the cloud. Keeping it in a **versioned GCS bucket** instead of on your laptop means
it survives a lost machine, can be shared with teammates (GCS backends lock state during apply), and every write can be rolled back.

The bucket can't hold the state of the stack that creates it, so `bootstrap/` is a tiny stack with **local** state:
```bash
cd bootstrap
cp terraform.tfvars.example terraform.tfvars 2>/dev/null || echo 'project_id = "'$PROJECT_ID'"' > terraform.tfvars
terraform init && terraform apply           # creates gs://$PROJECT_ID-tfstate
cd ../terraform
```
Point the main stack at that bucket. Backend blocks can't use variables, so the bucket name is passed at init time:
```bash
echo 'project_id = "'$PROJECT_ID'"' > terraform.tfvars
terraform init -backend-config="bucket=$PROJECT_ID-tfstate"
```
State ends up in `gs://$PROJECT_ID-tfstate/lab6/social-api/default.tfstate`.

## Step 1: Create the image registry first (the chicken-and-egg step)
The Cloud Run service needs an image that already exists, and the image needs a registry. So create only the registry (and the APIs it depends on) first:

```bash
terraform apply -target=google_artifact_registry_repository.repo
```

## Step 2: Build and push the image
```bash
gcloud auth configure-docker $REGION-docker.pkg.dev

IMAGE=$REGION-docker.pkg.dev/$PROJECT_ID/social-app/social-api:v1
# --platform matters on Apple Silicon Macs: Cloud Run runs linux/amd64.
docker build --platform linux/amd64 -t $IMAGE ../app
docker push $IMAGE
```
> If you skip `--platform linux/amd64` on an M-series Mac, the deploy fails with
> *"exec format error"* / *"container failed to start"*.

## Step 3: Create everything else
```bash
terraform apply          # Cloud SQL takes ~10 minutes to create
terraform output
```

## Step 4: Test
```bash
URL=$(terraform output -raw service_url)
../test_api.sh $URL /path/to/some/photo.jpg
```

Or by hand:
```bash
TOKEN=$(curl -s -X POST $URL/login -H 'Content-Type: application/json' \
  -d '{"username":"alice","password":"alice123"}' | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')

curl -X POST $URL/images -H "Authorization: Bearer $TOKEN" -F file=@cat.jpg -F caption="my cat"
curl $URL/images -H "Authorization: Bearer $TOKEN"
curl $URL/images/1 -H "Authorization: Bearer $TOKEN" -o cat_copy.jpg
```
Check the bucket too: `gcloud storage ls -r gs://$(terraform output -raw bucket_name)`.
You can paste a token into https://jwt.io to see its claims (`sub`, `username`, `exp`).

## Step 5: Deploy a code change
Pushing the same `:v1` tag again does **not** redeploy, because Terraform sees no config change. Bump the tag:
```bash
IMAGE=$REGION-docker.pkg.dev/$PROJECT_ID/social-app/social-api:v2
docker build --platform linux/amd64 -t $IMAGE ../app && docker push $IMAGE
terraform apply -var image_tag=v2
```
Each deploy creates a new **revision**. You can see them in the console under Cloud Run → social-api → Revisions.

## Step 6: Logs and metrics
```bash
gcloud run services logs read social-api --region $REGION --limit 50
```
Console: Cloud Run → social-api → **Logs** / **Metrics**. Watch for cold starts after the service scales to zero.

## Step 7: Clean up (do this! Cloud SQL bills even when idle)
```bash
terraform destroy                 # main stack: Cloud Run, Cloud SQL, bucket, ...
# Optional: also remove the state bucket (it has force_destroy = false, so empty it first)
gcloud storage rm -r gs://$PROJECT_ID-tfstate
cd ../bootstrap && terraform state rm google_storage_bucket.tfstate
```
Simplest of all: delete the whole lab project with `gcloud projects delete $PROJECT_ID`.

---

## Run locally (optional)
```bash
docker run -d --name pg -e POSTGRES_USER=app -e POSTGRES_PASSWORD=app-password-123 \
  -e POSTGRES_DB=social -p 5432:5432 postgres:15
cd app && pip install -r requirements.txt
BUCKET_NAME=<bucket from terraform output> python app.py   # uploads go to the real bucket via your ADC
```

## Troubleshooting
| Symptom | Fix |
|---|---|
| `allUsers` IAM binding fails (*"domain restricted sharing"*) | Your org blocks public services. Remove the `public` resource and call with `-H "Authorization: Bearer $(gcloud auth print-identity-token)"`. Your app JWT would then need another header (e.g. `X-Auth`), so a personal project is easier. |
| `Cloud Resource Manager API has not been used in project ...` | Enable it (see Prerequisites). If you just did, wait 1–2 minutes and re-run `terraform apply`: newly enabled APIs take a moment to propagate. |
| Container fails to start, `exec format error` | Rebuild with `--platform linux/amd64` |
| `connection to server on socket "/cloudsql/..." failed` | Check the SA has `cloudsql.client` and that `DB_HOST` matches `terraform output db_connection_name` |
| `403 ... storage.objects.create` | Bucket IAM binding missing or not yet propagated (wait a minute) |
| Cloud SQL instance name already in use | Names are reserved ~1 week after delete. The random suffix avoids this; `terraform apply -replace=random_id.suffix` gives you a new one. |

## Lab shortcuts that are NOT production practice
- Plaintext hardcoded passwords: hash them (bcrypt/argon2) and add a signup flow
- Secrets in Terraform variables and env vars: use **Secret Manager** (Cloud Run can mount secrets)
- DB password ends up in Terraform state: use a remote state bucket and IAM DB auth
- Images streamed through the app: use **signed URLs** so clients download straight from GCS
- One DB connection per request: use a connection pool (e.g. SQLAlchemy) or the Cloud SQL Python Connector
- Tables created on startup: use migrations (Alembic)
