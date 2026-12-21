# Student Registration System — CI/CD to AWS (GitHub Actions → Amazon ECR → EC2)

[![CI/CD](https://github.com/ShreyalAcharya/Graded-Assignment-on-CI-CD-Pipelines/actions/workflows/ci-cd.yml/badge.svg?branch=main)](https://github.com/ShreyalAcharya/Graded-Assignment-on-CI-CD-Pipelines/actions/workflows/ci-cd.yml)

A **Flask + MongoDB** student registration app (forked from
[mohanDevOps-arch/flask_Practice](https://github.com/mohanDevOps-arch/flask_Practice)) with a complete
**GitHub Actions** CI/CD pipeline. Every push to `main` is tested, packaged into a Docker image tagged with the
commit SHA, pushed to **Amazon ECR**, deployed to an **EC2** instance over SSH (replacing the running container),
verified through a `/health` endpoint, and reported by a **customized success or failure email**.

> Tool choice: **GitHub Actions only** (no Jenkinsfile). Pipeline file: [`.github/workflows/ci-cd.yml`](.github/workflows/ci-cd.yml)

---

## Contents

1. [What the pipeline does](#1-what-the-pipeline-does)
2. [Repository layout](#2-repository-layout)
3. [The application, the `/health` endpoint and the tests](#3-the-application-the-health-endpoint-and-the-tests)
4. [AWS prerequisites (one-time manual setup)](#4-aws-prerequisites-one-time-manual-setup)
5. [Configure the pipeline: GitHub secrets and variables](#5-configure-the-pipeline-github-secrets-and-variables)
6. [How the deploy step connects to EC2 (SSH) and why](#6-how-the-deploy-step-connects-to-ec2-ssh-and-why)
7. [Email notifications](#7-email-notifications)
8. [Demonstrating the failure path](#8-demonstrating-the-failure-path)
9. [Deploying manually if the pipeline is unavailable](#9-deploying-manually-if-the-pipeline-is-unavailable)
10. [Evidence (screenshots)](#10-evidence-screenshots)
11. [Security notes](#11-security-notes)
12. [Troubleshooting](#12-troubleshooting)

---

## 1. What the pipeline does

```mermaid
flowchart LR
    P([git push to main]) --> S1[1 Checkout] --> S2[2 Install deps<br/>requirements.txt] --> S3{3 Test<br/>pytest}
    S3 -- any test fails --> F([8 Email: ❌ FAILED at Test<br/>build/push/deploy skipped])
    S3 -- all pass --> S4[4 Build image<br/>tag = commit SHA<br/>+ smoke test] --> S5[5 Push to<br/>Amazon ECR] --> S6[6 Deploy to EC2 via SSH<br/>pull · stop/rm old · run new<br/>/health gate + rollback] --> S7{7 Verify<br/>/health from runner}
    S7 -- healthy for this SHA --> OK([8 Email: ✅ SUCCESS])
    S4 & S5 & S6 & S7 -. on failure .-> F2([8 Email: ❌ FAILED at that stage])
```

| # | Stage | What happens | Gate |
|---|-------|--------------|------|
| 1 | **Checkout** | `actions/checkout` pulls the pushed commit. | — |
| 2 | **Install dependencies** | Python 3.12, `pip install -r requirements.txt -r requirements-dev.txt`. | Fails the run if install fails. |
| 3 | **Test** | `pytest` (11 tests, success + failure cases) against a throwaway MongoDB service container. | **Any failing test stops the pipeline here** — Build, Push and Deploy are skipped, so a broken app can never reach EC2. |
| 4 | **Build** | `docker build` tagged **`<ecr-repo>:<full git commit SHA>`** (never just `latest`). The SHA is also baked into the image as `APP_VERSION`. The image is then started on the runner and must answer `/health` (smoke test). | Broken images never reach ECR. |
| 5 | **Push to ECR** | Logs in to AWS (access keys **or** OIDC role) and ECR, pushes the SHA-tagged image. | — |
| 6 | **Deploy to EC2** | Temporarily allows the runner's IP in the security group, SSHes to the instance and runs [`scripts/deploy.sh`](scripts/deploy.sh): ECR login with the **instance role**, `docker pull`, **stop + remove the running container**, `docker run` the new one with `--restart unless-stopped`, then polls `/health` on the instance. | **Deploy gate:** `/health` must return `status: ok` **for this commit's version** and the container must not be restarting. A container that starts and crashes is a failed deployment; the previous image is automatically restored and the step fails. |
| 7 | **Verify** | The runner calls `http://<EC2_HOST>:5000/health` from outside and checks `status == ok` and `version == <commit SHA>`. | Proves the new version is reachable from outside. |
| 8 | **Notify** | Always runs. Works out the outcome of every stage and emails a customized message (different subject, colour and content for success vs failure, naming the failed stage). | — |

Triggers: `on: push` to **`main`** (every push) plus a manual **Run workflow** button (`workflow_dispatch`).

---

## 2. Repository layout

```
.
├── app.py                         # Flask app (original routes untouched) + new /health route
├── templates/                     # Jinja2 templates (unchanged)
├── test_app.py                    # pytest suite: core routes, success AND failure cases
├── conftest.py                    # points tests at a throwaway test DB (never your real one)
├── requirements.txt               # runtime deps (pinned) - installed into the image
├── requirements-dev.txt           # test-only deps (pytest)
├── Dockerfile                     # production image: python:3.12-slim + gunicorn, non-root
├── .dockerignore
├── .env.example                   # template for local .env (the real .env is git-ignored)
├── .github/workflows/ci-cd.yml    # THE pipeline (GitHub Actions)
├── scripts/
│   ├── deploy.sh                  # runs ON EC2: pull, replace container, health gate, rollback
│   ├── ec2-bootstrap.sh           # EC2 user-data: installs Docker (+ AWS CLI on Ubuntu)
│   └── ci/notify.py               # builds the customized success/failure email + run summary
├── aws/
│   ├── setup-aws.sh                     # one-shot AWS setup (run in CloudShell): ECR, IAM/OIDC, SG, EC2, EIP
│   ├── teardown-aws.sh                  # deletes everything setup-aws.sh created
│   ├── github-actions-iam-policy.json   # least-privilege policy for the pipeline's AWS identity
│   └── github-oidc-trust-policy.json    # keyless OIDC role trust policy
└── docs/screenshots/              # evidence: pipeline runs and emails
```

Changed in `app.py` (besides adding `/health`): the upstream code always passed `tlsCAFile=certifi.where()`,
which **forces TLS** and only works with MongoDB Atlas — every connection to a plain MongoDB (the CI test
database, the MongoDB container on EC2) failed with *SSL handshake failed*. The CA bundle is now applied only
when the connection string uses TLS (`mongodb+srv://` or `tls=true`). The first pipeline run caught this.

Removed from the upstream repo: `start_flask.sh` (it contained a hard-coded MongoDB connection string with a
password), `azure-pipelines.yml` and the upstream `securegate` workflows — the assignment asks for exactly one
pipeline tool, and no credentials may live in the repository.

---

## 3. The application, the `/health` endpoint and the tests

| Route | Method | Purpose |
|-------|--------|---------|
| `/` | GET | List students |
| `/add` | GET / POST | Add a student |
| `/update/<id>` | GET / POST | Edit a student |
| `/delete/<id>` | GET | Delete a student |
| **`/health`** | GET | **Deploy-verification endpoint** (added for this assignment) |

`/health` pings MongoDB and reports the image version (the git commit SHA baked in at build time):

```json
200  {"status": "ok",    "mongo": "up",   "version": "4f9c2a7e1b3d5f60718293a4b5c6d7e8f9012345"}
503  {"status": "error", "mongo": "down", "version": "4f9c2a7...", "error": "ServerSelectionTimeoutError"}
```

Returning the version lets the pipeline prove that **the new container** — not an old one that is still
running — is the one answering.

In the container the app runs under **gunicorn** (2 workers × 4 threads) instead of Flask's debug server.

### Tests (`test_app.py`)

| Success cases | Failure cases |
|---------------|---------------|
| home page lists students | `/health` returns **503** when MongoDB is unreachable |
| add student (POST) and add form (GET) | unknown URL returns **404** |
| update student | POST `/add` with missing fields returns **400** and stores nothing |
| delete student | `/update/<malformed id>` returns **500** and modifies nothing |
| `/health` returns 200 + version | POST to `/delete/<id>` returns **405** and the record survives |

`conftest.py` sets `MONGO_URI` to a **test** database *before* `app.py` is imported (and `load_dotenv()` never
overrides an existing variable), so running the tests can never wipe a real database configured in `.env`.

### Run locally

```bash
python -m venv venv && source venv/bin/activate        # Windows: venv\Scripts\activate
pip install -r requirements.txt -r requirements-dev.txt
cp .env.example .env                                   # then edit MONGO_URI / SECRET_KEY

docker run -d --name mongo -p 27017:27017 mongo:7      # local MongoDB for the app and the tests
pytest -v                                              # run the test suite
python app.py                                          # http://localhost:5000

# or run the production image
docker build --build-arg APP_VERSION=local -t student-registration-app:local .
docker run --rm -p 5000:5000 --add-host=host.docker.internal:host-gateway \
  -e MONGO_URI="mongodb://host.docker.internal:27017/studentDB" student-registration-app:local
curl http://localhost:5000/health
```

---

## 4. AWS prerequisites (one-time manual setup)

The defaults below use region **`ap-south-1` (Mumbai)** and ECR repository **`student-registration-app`**;
change them with the repository variables in [section 5](#5-configure-the-pipeline-github-secrets-and-variables).

### Quick path: one script in AWS CloudShell (what this repo was set up with)

Everything in 4.1–4.5 is automated by [`aws/setup-aws.sh`](aws/setup-aws.sh). Open **AWS CloudShell** (the `>_`
icon in the console, region Mumbai) and run:

```bash
git clone https://github.com/ShreyalAcharya/Graded-Assignment-on-CI-CD-Pipelines.git
cd Graded-Assignment-on-CI-CD-Pipelines && bash aws/setup-aws.sh
```

It is safe to re-run, tags everything `Project=cicd-assignment`, uses **keyless OIDC** for GitHub Actions (no AWS
access keys exist anywhere), and prints the exact values for the GitHub secrets. The SSH private key is saved in
CloudShell as `~/student-app-key.pem` (download it with *Actions → Download file*). When the assignment is graded,
`bash aws/teardown-aws.sh` deletes all of it.

The manual equivalent of each step:

### 4.1 ECR repository

```bash
aws ecr create-repository --repository-name student-registration-app \
  --image-scanning-configuration scanOnPush=true --region ap-south-1
```

### 4.2 AWS identity for the pipeline (choose one)

The pipeline needs to push to ECR and (recommended) open/close a security-group rule for the runner.
Use the least-privilege policy in [`aws/github-actions-iam-policy.json`](aws/github-actions-iam-policy.json)
(replace `<AWS_REGION>`, `<AWS_ACCOUNT_ID>`, `<SECURITY_GROUP_ID>`).

* **Option A — IAM user + access keys (simplest).** IAM → Users → create `github-actions-cicd` (no console
  access) → attach the policy above → Security credentials → create access key → store as
  `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` secrets.
* **Option B — OIDC role (no long-lived keys).** IAM → Identity providers → add
  `token.actions.githubusercontent.com` (audience `sts.amazonaws.com`) → create a role with the trust policy
  [`aws/github-oidc-trust-policy.json`](aws/github-oidc-trust-policy.json) and the permissions policy above →
  store its ARN as `AWS_ROLE_ARN` (and do **not** set the access-key secrets).

### 4.3 IAM role for the EC2 instance (pull from ECR)

IAM → Roles → *AWS service: EC2* → attach **`AmazonEC2ContainerRegistryReadOnly`** → name it
`ec2-ecr-pull-role`. The instance uses this role to log in to ECR, so **no AWS keys are stored on the server**.

### 4.4 Security group (and why each rule exists)

| Type | Port | Source | Why |
|------|------|--------|-----|
| SSH | 22 | **My IP** only | For your own manual SSH. The pipeline does **not** need 22 open to the world: on every run it adds a temporary rule for the runner's own `/32` IP and removes it again at the end of the run (even if the run fails). |
| Custom TCP | 5000 | `0.0.0.0/0` | This is the application's public web endpoint — anyone (including the grader) must be able to open it in a browser. If you prefer a private demo, restrict it to *My IP*; the pipeline also opens 5000 for its own IP while verifying. |

MongoDB (27017) is **not** published at all — the database container is only reachable on a private Docker
network inside the instance.

> If you do not set `EC2_SECURITY_GROUP_ID`, the temporary-rule step is skipped and port 22 must be reachable
> from GitHub-hosted runners (whose IPs change constantly), which in practice means `0.0.0.0/0`. Setting the
> secret is strongly recommended.

### 4.5 EC2 instance

1. **AMI:** Amazon Linux 2023 (recommended) or Ubuntu 22.04/24.04, **x86_64** (the image is built on an
   x86_64 runner — don't use a Graviton/ARM instance). **Type:** `t2.micro` / `t3.micro`.
2. **Key pair:** create/download a `.pem` key. Keep it private — its contents go into the `EC2_SSH_KEY` secret.
3. **Network:** the security group from 4.4, auto-assign public IP enabled.
4. **IAM instance profile:** `ec2-ecr-pull-role` from 4.3.
5. **Advanced details → User data:** paste [`scripts/ec2-bootstrap.sh`](scripts/ec2-bootstrap.sh)
   (installs and enables Docker, adds the login user to the `docker` group, ensures the AWS CLI exists).
6. *(Recommended)* allocate an **Elastic IP** and associate it, so `EC2_HOST` does not change on stop/start.

Check it once over SSH:

```bash
ssh -i my-key.pem ec2-user@<EC2_PUBLIC_IP>
docker ps                                                       # Docker works without sudo
aws ecr get-login-password --region ap-south-1 >/dev/null && echo "instance role can reach ECR"
```

### 4.6 MongoDB

* **Default (nothing to configure):** if the `MONGO_URI` secret is **not** set, `deploy.sh` runs a `mongo:7`
  container (`student-mongo`) on the instance with a persistent volume (`student-mongo-data`) on a private Docker
  network, and points the app at it. Data survives redeploys and reboots.
* **MongoDB Atlas:** set the `MONGO_URI` secret to your own connection string
  (`mongodb+srv://<user>:<password>@<cluster>/studentDB?...`) and add the instance's public IP under
  Atlas → Network Access.

### 4.7 SMTP for the emails (Gmail example)

Turn on 2-Step Verification for the Google account → <https://myaccount.google.com/apppasswords> → create an
App Password. Use `SMTP_SERVER=smtp.gmail.com`, `SMTP_PORT=465`, `SMTP_USERNAME=<you>@gmail.com`,
`SMTP_PASSWORD=<16-character app password>`. (Outlook/Office 365: `smtp.office365.com`, port `587`;
Amazon SES SMTP credentials also work — then set `EMAIL_FROM` to a verified address.)

---

## 5. Configure the pipeline: GitHub secrets and variables

GitHub → repository → **Settings → Secrets and variables → Actions**. Nothing sensitive is in the repository
or the workflow file.

**Secrets**

| Secret | Required | Example / format | Used for |
|--------|----------|------------------|----------|
| `AWS_ACCESS_KEY_ID` | Option A | `AKIA...` | ECR push, security-group rule |
| `AWS_SECRET_ACCESS_KEY` | Option A | `wJalr...` | 〃 |
| `AWS_ROLE_ARN` | Option B | `arn:aws:iam::123456789012:role/github-actions-cicd` | keyless OIDC login instead of keys |
| `EC2_HOST` | ✅ | `13.233.10.20` (Elastic IP) or public DNS | SSH target and public `/health` check |
| `EC2_USER` | optional | `ec2-user` (default) · `ubuntu` on Ubuntu | SSH user |
| `EC2_SSH_KEY` | ✅ | entire `.pem` file, including the `-----BEGIN ...-----` / `-----END ...-----` lines | SSH authentication |
| `EC2_SECURITY_GROUP_ID` | recommended | `sg-0123456789abcdef0` | temporary per-run SSH/app-port rule for the runner |
| `MONGO_URI` | optional | Atlas connection string | leave unset to use the MongoDB container on the instance |
| `FLASK_SECRET_KEY` | optional | long random string | Flask `SECRET_KEY` (generated once on the instance if unset) |
| `SMTP_SERVER` | ✅ for email | `smtp.gmail.com` | email |
| `SMTP_PORT` | optional | `465` (default) or `587` | email |
| `SMTP_USERNAME` | ✅ for email | `you@gmail.com` | email |
| `SMTP_PASSWORD` | ✅ for email | Gmail App Password | email |
| `EMAIL_TO` | ✅ for email | `you@gmail.com, teammate@example.com` | recipients |
| `EMAIL_FROM` | optional | `you@gmail.com` | sender (defaults to `SMTP_USERNAME`) |

**Variables** (not secret, optional)

| Variable | Default |
|----------|---------|
| `AWS_REGION` | `ap-south-1` |
| `ECR_REPOSITORY` | `student-registration-app` |

With the GitHub CLI (from the repository folder):

```bash
gh secret set EC2_SSH_KEY < my-key.pem
gh secret set EC2_HOST --body "13.233.10.20"
gh secret set EC2_SECURITY_GROUP_ID --body "sg-0123456789abcdef0"
gh secret set AWS_ACCESS_KEY_ID --body "AKIA..."
gh secret set AWS_SECRET_ACCESS_KEY            # prompts, so the key is not saved in shell history
gh secret set SMTP_SERVER --body "smtp.gmail.com"
gh secret set SMTP_USERNAME --body "you@gmail.com"
gh secret set SMTP_PASSWORD                     # prompts
gh secret set EMAIL_TO --body "you@gmail.com"
gh variable set AWS_REGION --body "ap-south-1"
```

Then start the first run: **Actions → CI/CD - Flask app to EC2 → Run workflow**, or push any commit to `main`.

---

## 6. How the deploy step connects to EC2 (SSH) and why

**Method: SSH** from the GitHub-hosted runner, using a private key stored in the `EC2_SSH_KEY` secret.

1. **Open the door for this run only.** With the pipeline's AWS identity the runner adds two inbound rules to the
   instance's security group — tcp/22 and tcp/5000 from **its own public IP `/32`** — tagged with the run ID.
2. **Connect.** The key is written to a `600` file on the ephemeral runner; SSH runs with `BatchMode=yes`
   (never prompts) and `StrictHostKeyChecking=accept-new`.
3. **Run the deploy script remotely.** [`scripts/deploy.sh`](scripts/deploy.sh) is streamed to `bash -s` on the
   instance, with `IMAGE_URI`, `MONGO_URI`, etc. exported in front of it — so secrets never appear on a command
   line, in the instance's process list, or in the repository. On the instance the script:
   * logs in to ECR with the **instance role** (`aws ecr get-login-password | docker login`),
   * `docker pull <registry>/student-registration-app:<commit SHA>`,
   * writes the runtime config to `~/student-registration-app/app.env` (mode `600`),
   * **stops and removes the running `student-registration-app` container** (remembering its image),
   * `docker run -d --restart unless-stopped -p 5000:5000 --env-file app.env <new image>`,
   * polls `http://127.0.0.1:5000/health` until it reports `status: ok` **and** `version == <commit SHA>`, then
     checks the container is still running with `RestartCount == 0`,
   * on failure prints the container logs, **rolls back** to the previous image and exits non-zero → the
     Deploy stage fails and the failure email is sent,
   * removes old image tags (keeps current + previous for rollback).
4. **Close the door.** An `if: always()` step revokes the temporary rules and deletes the key file, whether the
   run succeeded or failed.

**Why SSH instead of SSM Run Command?**

* It is the simplest reliable path: no SSM agent registration, no `ssm:SendCommand` permissions, no polling for
  command results.
* The deploy output (pull progress, health-check attempts, container logs on failure) streams **live into the
  Actions log** and is attached to the failure email.
* The same `deploy.sh` works by hand over a normal SSH session (see section 9).
* SSH's usual weakness — port 22 open to the internet — is removed by the per-run `/32` security-group rule.
  (SSM would avoid port 22 entirely; it is the natural next step for a production setup.)

---

## 7. Email notifications

Sent by the last step on **every** run (`if: always()`), using [`dawidd6/action-send-mail`](https://github.com/dawidd6/action-send-mail)
with SMTP settings from secrets. The content is generated by [`scripts/ci/notify.py`](scripts/ci/notify.py) from
the real outcome of every step. The same report is also written to the run's **Summary** page.

| | Success email | Failure email |
|---|---|---|
| Subject | `✅ SUCCESS \| <repo> deployed to EC2 \| main@<sha7>` | `❌ FAILED at <Stage> stage \| <repo> \| main@<sha7>` |
| Look | green header | red header, high priority |
| Commit SHA + branch | ✅ (linked) | ✅ (linked) |
| Commit message, who triggered it | ✅ | ✅ |
| Docker image pushed to ECR (full URI + tag) | ✅ | shown as *NOT pushed* when the run stopped earlier |
| EC2 target updated (host + instance ID) | ✅ + app URL + live `/health` response | *not touched* / *rolled back* as appropriate |
| **Which stage failed** | — | ✅ Test / Build / Push to ECR / Deploy to EC2 / Verify, plus what that means |
| Failing test names | — | ✅ (Test stage) |
| Log excerpt + full log attached | — | ✅ last 40 lines inline, full stage log attached |
| Stage-by-stage table | ✅ | ✅ (✅ / ❌ / ⏭️ skipped) |
| Link to the pipeline run and logs | ✅ | ✅ "Investigate the failure in the pipeline logs" button |

If `SMTP_SERVER` is not set, the run shows a warning and skips the email instead of failing.

---

## 8. Demonstrating the failure path

1. Break a test on purpose, e.g. in `test_app.py` → `test_home_page` change the assertion to
   `assert b"This text is not on the page" in response.data`.
2. `git commit -am "Demo: intentionally failing test" && git push`
3. The run goes red at **3. Test**; Build, Push, Deploy and Verify show as *skipped* (nothing reaches ECR or
   EC2), and you receive **"❌ FAILED at Test stage …"** listing the failing test, with `pytest.log` attached.
4. Restore it: `git revert --no-edit HEAD && git push` → the next run is green again and a success email
   arrives.

Other failure paths you can show: remove the `EC2_SSH_KEY` secret (fails at *Deploy to EC2*), or set a wrong
`ECR_REPOSITORY` variable (fails at *Push to ECR*).

> To push documentation-only commits (e.g. screenshots) without deploying, put `[skip ci]` in the commit message.

---

## 9. Deploying manually if the pipeline is unavailable

Run from Git Bash/WSL (Windows) or any Linux/macOS shell with Docker and the AWS CLI configured:

```bash
# 1. Build and push an image tagged with the current commit
export AWS_REGION=ap-south-1
export ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
export REGISTRY=$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com
export TAG=$(git rev-parse HEAD)
export IMAGE_URI=$REGISTRY/student-registration-app:$TAG

docker build --build-arg APP_VERSION=$TAG -t $IMAGE_URI .
aws ecr get-login-password --region $AWS_REGION | docker login --username AWS --password-stdin $REGISTRY
docker push $IMAGE_URI

# 2. Deploy it on the instance with the same script the pipeline uses
scp -i my-key.pem scripts/deploy.sh ec2-user@<EC2_HOST>:~/deploy.sh
ssh -i my-key.pem ec2-user@<EC2_HOST> "IMAGE_URI=$IMAGE_URI AWS_REGION=$AWS_REGION bash ~/deploy.sh"
```

Or entirely by hand on the instance (equivalent to what `deploy.sh` does):

```bash
aws ecr get-login-password --region ap-south-1 | docker login --username AWS --password-stdin <REGISTRY>
docker pull <REGISTRY>/student-registration-app:<TAG>
docker network create studentapp-net 2>/dev/null || true
docker run -d --name student-mongo --restart unless-stopped --network studentapp-net \
  -v student-mongo-data:/data/db mongo:7 2>/dev/null || true          # skip if you use Atlas
docker stop student-registration-app && docker rm student-registration-app
docker run -d --name student-registration-app --restart unless-stopped --network studentapp-net \
  -p 5000:5000 --env-file ~/student-registration-app/app.env <REGISTRY>/student-registration-app:<TAG>
curl -s http://localhost:5000/health
```

**Rollback** = deploy an older tag: list them with
`aws ecr describe-images --repository-name student-registration-app --query 'sort_by(imageDetails,&imagePushedAt)[].imageTags' --output text`
and run `deploy.sh` with that `IMAGE_URI`.

---

## 10. Evidence (screenshots)

Stored in [`docs/screenshots/`](docs/screenshots/).

| # | What it shows |
|---|---------------|
| 1 | Full pipeline run, all stages green, ending in a successful EC2 deployment |
| 1b | The same run's summary page: image tag = commit SHA, EC2 instance, live `/health` answer |
| 2 | Success email received |
| 3 | App running on EC2 (`http://<EC2_HOST>:5000/` and `/health`) |
| 4 | Intentionally broken run — pipeline stopped at **Test**, later stages skipped |
| 4b | The same failed run's summary page: failed stage, image *not* pushed, EC2 *not* touched |
| 5 | Failure email received, naming the **Test** stage |
| 6 | ECR repository showing images tagged with commit SHAs |
| 7 | A later deploy log: the running container (`f0f18ef…`) is stopped and removed, the new one (`c2ad814…`) started and verified by `/health` |

![1 - successful pipeline run](docs/screenshots/01-pipeline-success.png)
![1b - run summary](docs/screenshots/01b-run-summary.png)
![2 - success email](docs/screenshots/02-success-email.png)
![3 - app on EC2](docs/screenshots/03-app-on-ec2.png)
![4 - failed run stopped at Test](docs/screenshots/04-pipeline-failed-at-test.png)
![4b - failed run summary](docs/screenshots/04b-failed-run-summary.png)
![5 - failure email](docs/screenshots/05-failure-email.png)
![6 - ECR image tags](docs/screenshots/06-ecr-image-tags.png)
![7 - deploy replaces the running container](docs/screenshots/07-deploy-replaces-container.png)

---

## 11. Security notes

* No credentials in the repository: AWS keys/role, SSH key, EC2 host, Mongo URI and SMTP settings are GitHub
  Secrets; `.env`, `*.pem` and keys are git-ignored and docker-ignored; the upstream `start_flask.sh` with an
  embedded database password was removed.
* The EC2 instance pulls from ECR with an **instance role** (read-only) — no AWS keys on the server.
* The pipeline's AWS identity is limited to pushing to one ECR repository and editing one security group
  (or use keyless OIDC).
* Port 22 is closed to the internet; each run opens it for the runner's `/32` only and closes it afterwards.
* The container runs as a non-root user, under gunicorn (not the Flask debug server), with
  `--restart unless-stopped` and log rotation. MongoDB is not exposed outside the instance.
* Runtime secrets on the instance live in a `600`-permission env file, not in the image.

---

## 12. Troubleshooting

| Symptom | Fix |
|---------|-----|
| *Credentials could not be loaded* (Push to ECR) | Set `AWS_ACCESS_KEY_ID` + `AWS_SECRET_ACCESS_KEY`, **or** `AWS_ROLE_ARN` with the OIDC provider created. |
| *Not authorized to perform sts:AssumeRoleWithWebIdentity* | The role's trust policy must match GitHub's `sub` claim. Repos created after 15 July 2026 use the immutable format `repo:OWNER@OWNER_ID/REPO@REPO_ID:ref:refs/heads/main` (this repo: `repo:ShreyalAcharya@51136352/Graded-Assignment-on-CI-CD-Pipelines@1505713847:...`). `aws/setup-aws.sh` trusts both formats. |
| `name unknown: The repository ... does not exist` | Create the ECR repo (4.1) or set the `ECR_REPOSITORY` variable / `AWS_REGION` to match it. |
| *UnauthorizedOperation* on `authorize-security-group-ingress` | Add the security-group statement of `aws/github-actions-iam-policy.json` with your SG ID. |
| SSH *Connection timed out* | Wrong `EC2_HOST` (IP changed? use an Elastic IP) or `EC2_SECURITY_GROUP_ID` missing/wrong. |
| SSH *Permission denied (publickey)* | `EC2_USER` must be `ec2-user` (Amazon Linux) or `ubuntu`; `EC2_SSH_KEY` must be the whole `.pem` including BEGIN/END lines. |
| `no basic auth credentials` / *AccessDenied* pulling on EC2 | Attach `ec2-ecr-pull-role` (AmazonEC2ContainerRegistryReadOnly) to the instance. |
| Deploy gate fails, `/health` says `"mongo": "down"` | Atlas: allow the instance IP in Network Access, check `MONGO_URI`. Local mongo: `docker logs student-mongo`. |
| Deploy passes but **Verify** fails | Port 5000 not reachable from the runner — check the security group rule for 5000. |
| Email step: *Invalid login* | Use a Gmail **App Password**, not your normal password; port 465. |
| Pipeline did not start on push | Branch must be `main`; commit message must not contain `[skip ci]`; Actions must be enabled for the repo. |

---

## License

MIT — see [LICENSE](LICENSE). Original application by
[mohanDevOps-arch/flask_Practice](https://github.com/mohanDevOps-arch/flask_Practice).
