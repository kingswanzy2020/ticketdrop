# Security measures

What is in place to protect the platform, from the images to the cluster. The reasons and costs are in [DECISIONS.md](DECISIONS.md).

- Distroless container images: Every service runs in an image with no shell and no package manager, which reduces what an attacker can do inside a compromised container.

- Non-root containers: Every service runs as an unprivileged user (UID 65532) rather than root.

- Gateway route allowlist: The gateway forwards only the routes that are explicitly listed, so a new endpoint on a service is not public until it is deliberately added.

- Internal routes kept private: Routes under `/internal/` exist only for service-to-service calls and are never exposed through the gateway.

- Shopfront uses only the public API: The web service has no private route into any service, so it can do nothing a member of the public could not.

- Separate admin port: Health checks and Prometheus metrics are served on a different port from the application, so they are not exposed alongside the public API.

- Database per service: Each service is configured with only its own database and never queries another service's tables. On Kubernetes each service also has its own login, which can open only its own database. On Docker Compose the databases share one login.

- Environment-only configuration: No settings or credentials are hardcoded in the application, and `.env` files, Terraform state and variable files are excluded from the repository.

- Bounded service calls: Calls between services have a timeout, so a slow dependency cannot exhaust another service's resources.

- Pinned image versions: Base images and dependencies are pinned to specific versions rather than `latest`.

- Default-deny network: On Kubernetes every application pod is denied all traffic by default, and each service is allowed only the connections it needs.

- Restricted pods: The application namespace enforces the `restricted` Pod Security Standard, so a pod that asks to run as root is refused.

- An AWS role per service: Each service that uses AWS has its own role, limited to what it needs: its own queue, its own database secret, and publishing to the events topic. The roles are given through EKS Pod Identity, so there are no AWS keys in the cluster.

- No stored AWS keys in CI: GitHub Actions signs in to AWS through OIDC with short-lived credentials, and each role trusts only one kind of run.

- Scanning before merge: CI scans every image it builds with Trivy and the Go code with govulncheck. A critical vulnerability that has a fix blocks the merge.

- Passwords in Secrets Manager: The database passwords on EKS are kept in AWS Secrets Manager and reach the cluster through External Secrets, so they are never in Git or in Terraform state.

- Limited access to the cluster: The Kubernetes API answers only one address from outside, and access goes through EKS access entries.
