# Bookmarklet.link

## Deploy

https://bookmarklet.link/ is deployed by the **Deploy** workflow (`.github/workflows/deploy.yml`).

- It runs on every push to `main` that changes `frontend/` or the workflow.
- To deploy again without a change, open **Actions** → **Deploy** → **Run workflow** and pick `main`. Other branches fail at the AWS sign-in.
- **Re-run jobs** on an old run deploys that run's commit, not the latest one.

The workflow builds the frontend, uploads the new files to S3 without deleting the old ones, then uploads `index.html` with `Cache-Control: no-cache`, invalidates the CloudFront cache and waits for it, and finally checks that the site serves its scripts as JavaScript. If a run fails after uploading `index.html` (at the invalidation, the wait or the check), the new `index.html` may already be live, so look at the site before running it again.

### First-time setup

The workflow signs in to AWS with GitHub's OIDC provider, which must already exist in the account (`aws iam list-open-id-connect-providers` lists `token.actions.githubusercontent.com`).

1. Create the IAM role the workflow assumes. `terraform plan` should only add the role and its policy (`Plan: 2 to add, 0 to change, 0 to destroy.`); if it shows anything else, stop before applying.

   ```sh
   cd terraform
   terraform init
   terraform plan
   terraform apply
   ```

2. Still in `terraform/`, give the workflow the role and the CloudFront distribution:

   ```sh
   gh variable set AWS_IAM_ROLE_ARN --repo koki-develop/bookmarklet-link --body "$(terraform output -raw github_actions_role_arn)"
   gh variable set CLOUDFRONT_DISTRIBUTION_ID --repo koki-develop/bookmarklet-link --body "$(terraform output -raw cloudfront_distribution_id)"
   ```

### Testing the deploy script

```sh
frontend/scripts/deploy_test.sh
```

This runs `frontend/scripts/deploy.sh` with fake `aws` and `curl` commands, so nothing reaches AWS. The workflow runs it before every deploy.
