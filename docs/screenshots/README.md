# Screenshots (assignment evidence)

| File | Shows |
|------|-------|
| `01-pipeline-success.png` | Run #2: every step green, ending in a successful EC2 deployment |
| `01b-run-summary.png` | Run #2 summary: image tag = commit SHA, EC2 instance, live `/health` response |
| `02-success-email.png` | The "✅ SUCCESS …" email (sender address blurred) |
| `03-app-on-ec2.png` | The app at `http://3.110.36.15:5000/` and its `/health` endpoint |
| `04-pipeline-failed-at-test.png` | Run #4 (intentionally broken test): ❌ at "3. Test", Build/Push/Deploy/Verify skipped |
| `04b-failed-run-summary.png` | Run #4 summary: failed stage, image not pushed, EC2 not touched |
| `05-failure-email.png` | The "❌ FAILED at Test stage …" email naming the failing test (log excerpt shortened, marked) |
| `06-ecr-image-tags.png` | ECR repository with images tagged by commit SHA |
| `07-deploy-replaces-container.png` | Run #5 deploy log: old container stopped/removed, new one started and health-checked |

Commit screenshot-only changes with `[skip ci]` in the message so they do not trigger a deployment.
