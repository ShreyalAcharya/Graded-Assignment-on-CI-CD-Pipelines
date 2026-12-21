# Screenshots (assignment evidence)

Save the screenshots here with these exact names so they show up in the main README:

| File | Capture |
|------|---------|
| `01-pipeline-success.png` | Actions → the successful run, all stages green (expand the job so every step shows ✅) |
| `02-success-email.png` | The "✅ SUCCESS …" email in your inbox |
| `03-app-on-ec2.png` | Browser at `http://<EC2_HOST>:5000/` (and/or `/health`) |
| `04-pipeline-failed-at-test.png` | The intentionally broken run: ❌ at "3. Test", later steps skipped |
| `05-failure-email.png` | The "❌ FAILED at Test stage …" email showing the failing test |
| `06-ecr-image-tags.png` | ECR console → repository → images tagged with commit SHAs |

Tip: commit screenshots with `[skip ci]` in the message so adding them does not trigger a deployment.
