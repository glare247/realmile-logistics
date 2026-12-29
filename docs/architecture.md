# Realmile Logistics: Target Architecture

This is the picture we build towards. Every Terraform file, pipeline and Helm chart
in this repo should map to a box on these diagrams. If it is not on the picture,
ask "do we really need it?" before adding it.

**What the app is made of today (from the code):**

| Part | Tech | Where it lives in the repo |
|------|------|----------------------------|
| Frontend | Next.js (React) dashboard | `frontend/` |
| Backend API | FastAPI (Python), JWT auth, served by uvicorn on port 8000 | `app/`, `main.py` |
| Database | PostgreSQL (Neon today), schema managed by Alembic | `alembic/` |

On AWS the plan is: the frontend and backend run as pods on EKS, and PostgreSQL
moves to **Amazon RDS** in private subnets (Neon can stay for local dev).

---

## 1. The big picture

One diagram, every layer. The sections below zoom into each layer.

```mermaid
flowchart LR
    user([User's browser])
    dev([Developer])

    subgraph github[GitHub]
        repo[(App + infra repo<br/>main / dev / feature/*)]
        gitops[(Helm charts<br/>GitOps)]
        ci[GitHub Actions<br/>app pipeline + infra pipeline]
    end

    dockerhub[(Docker Hub<br/>image registry)]

    subgraph aws[AWS account]
        r53[Route 53<br/>custom domain]
        acm[ACM<br/>TLS certificate]
        tfstate[(S3 + DynamoDB<br/>Terraform state + lock)]

        subgraph vpc[VPC]
            alb[Application Load Balancer<br/>HTTPS 443]
            subgraph eks[EKS Auto Mode cluster]
                fe[Frontend pods<br/>Next.js]
                be[Backend pods<br/>FastAPI]
                argo[Argo CD<br/>+ Image Updater]
                mon[Prometheus<br/>Grafana<br/>Alertmanager]
            end
            rds[(RDS PostgreSQL)]
        end
        s3app[(S3 bucket<br/>app files)]
    end

    slack([Slack / Email])

    dev -->|git push / PR| repo
    repo -->|triggers| ci
    ci -->|push tagged image| dockerhub
    ci -->|terraform apply| aws
    ci -.->|state| tfstate

    argo -->|watches| gitops
    argo -->|deploys| fe & be
    fe & be -.->|pull image| dockerhub

    user -->|DNS lookup| r53
    user -->|HTTPS| alb
    acm -.->|cert| alb
    alb -->|/| fe
    alb -->|/api| be
    be --> rds
    be --> s3app

    mon -->|alerts| slack
    ci -->|notifications| slack
    argo -->|sync alerts| slack
```

**Why it is split this way:** each layer has one job. Terraform builds the
"land" (network + cluster), CI builds and checks the "goods" (images),
Argo CD "delivers" them to the cluster, and monitoring "watches the shop".
When something breaks, you know which layer to look at.

---

## 2. Network layer (VPC)

```mermaid
flowchart TB
    internet((Internet))
    igw[Internet Gateway]

    subgraph vpc["VPC 10.0.0.0/16"]
        subgraph azA["Availability Zone A"]
            pubA["Public subnet 10.0.1.0/24<br/>ALB, NAT Gateway"]
            privA["Private subnet 10.0.11.0/24<br/>EKS nodes + pods"]
            dbA["DB subnet 10.0.21.0/24<br/>RDS"]
        end
        subgraph azB["Availability Zone B"]
            pubB["Public subnet 10.0.2.0/24<br/>ALB"]
            privB["Private subnet 10.0.12.0/24<br/>EKS nodes + pods"]
            dbB["DB subnet 10.0.22.0/24<br/>RDS standby (optional)"]
        end
        rtPub{{"Public route table<br/>0.0.0.0/0 → IGW"}}
        rtPriv{{"Private route table<br/>0.0.0.0/0 → NAT"}}
        nat[NAT Gateway]
        s3ep[S3 Gateway Endpoint]
    end

    internet <--> igw
    igw <--> rtPub
    rtPub --- pubA & pubB
    pubA --- nat
    rtPriv --- privA & privB
    privA & privB -->|outbound only| nat
    privA & privB -->|private path to S3| s3ep
    privA & privB --> dbA & dbB
```

| Piece | What it does | Why |
|-------|--------------|-----|
| **2 Availability Zones** | Copies of everything in two data centres | If one AZ fails, the app keeps running. EKS also requires subnets in at least 2 AZs. |
| **Public subnets** | Hold only the load balancer and NAT Gateway | The only things that should face the internet. |
| **Private subnets** | Hold EKS nodes and pods | Pods cannot be reached directly from the internet. |
| **DB subnets** | Hold RDS, no internet route at all | The database is the most sensitive part, so it gets the most locked-down spot. |
| **Internet Gateway** | Door between the VPC and the internet | Needed for the public ALB. |
| **NAT Gateway** | Lets private pods go *out* (pull images, call APIs) but nothing comes *in* | Outbound access without exposing the pods. One NAT saves money while learning; one per AZ is the production best practice. |
| **S3 Gateway Endpoint** | Private road from the VPC to S3 | Free, faster, and S3 traffic stays off the NAT (which charges per GB). |

**Subnet tags matter:** public subnets get `kubernetes.io/role/elb = 1` and private
subnets get `kubernetes.io/role/internal-elb = 1`, so EKS knows where to place load balancers.

---

## 3. Kubernetes layer (EKS Auto Mode)

```mermaid
flowchart LR
    user([User]) -->|"https://app.your-domain"| alb

    subgraph public[Public subnets]
        alb["ALB<br/>(created from the Ingress)<br/>TLS via ACM"]
    end

    subgraph cluster["EKS Auto Mode (private subnets)"]
        ing[Ingress<br/>ingressClass: alb]
        subgraph ns["namespace: realmile"]
            feSvc[Service: frontend] --> fePods[Frontend pods]
            beSvc[Service: backend] --> bePods[Backend pods]
            hpaFe[HPA] -.->|scales| fePods
            hpaBe[HPA] -.->|scales| bePods
            np[[NetworkPolicies]]
        end
    end

    rds[(RDS PostgreSQL)]
    s3[(S3 bucket)]

    alb --> ing
    ing -->|"/"| feSvc
    ing -->|"/api"| beSvc
    fePods -->|API calls| beSvc
    bePods -->|"5432, SG allows<br/>only from cluster"| rds
    bePods -->|IAM via Pod Identity| s3
```

| Piece | What it does | Why |
|-------|--------------|-----|
| **EKS Auto Mode** | AWS runs the control plane *and* manages nodes, load balancing and storage for you | Less to maintain: no node groups to patch, and the ALB support is built in (no separate controller to install). |
| **Ingress** | One set of routing rules: `/` → frontend, `/api` → backend | One ALB, one domain, one certificate for the whole app. |
| **HPA** | Adds or removes pods based on CPU/memory | Handles traffic spikes without you watching it. Needs CPU/memory `requests` set on the pods. |
| **NetworkPolicies** | Firewall rules *between* pods | Only the backend may talk to the DB; the frontend cannot. Limits damage if one pod is hacked. |
| **Security groups** | Firewall rules at the AWS level | ALB accepts 443 from the internet; RDS accepts 5432 only from the cluster. |
| **Pod Identity** | Gives the backend pod an IAM role for S3 | No AWS keys stored in the app. |

---

## 4. CI pipeline (GitHub Actions → Docker Hub)

```mermaid
flowchart LR
    dev([Developer]) --> hooks["Local pre-commit<br/>fmt, validate, tflint,<br/>checkov, detect-secrets"]
    hooks -->|push feature/*| pr[Pull Request<br/>feature → dev → main]

    subgraph app_ci["App pipeline (on every push and PR)"]
        direction LR
        lint[Lint + pre-commit] --> test[Unit + integration tests]
        test --> sonar[SonarQube SAST<br/>Quality Gate]
        sonar --> build[Docker build]
        build --> trivy[Trivy image scan]
        trivy --> push[Push to Docker Hub<br/>tag: git SHA / semver]
        push --> bump[Update image tag<br/>in Helm values]
    end

    subgraph infra_ci["Infra pipeline (changes in terraform/)"]
        direction LR
        tfchk[fmt, validate,<br/>tflint, checkov] --> plan[terraform plan<br/>shown on the PR]
        plan --> apply[terraform apply<br/>after merge to main]
    end

    pr --> app_ci
    pr --> infra_ci
    apply -.->|state + lock| state[(S3 + DynamoDB)]
    push --> hub[(Docker Hub)]
```

**Branching rule:** work on `feature/*`, PR into `dev`, then PR `dev` into `main`.
`main` is protected: no direct pushes, and a review is required before merge.

**About the DynamoDB lock table:** newer Terraform versions (1.10+) can lock state with
a file in S3 itself (`use_lockfile = true`), and DynamoDB locking is now deprecated.
The plan asks for DynamoDB, so we build it, but it is worth knowing the modern option.

**Why tag images with the Git SHA:** every image points to the exact commit that built it,
so rollback is just "deploy the previous tag". Never rely on `latest`.

---

## 5. CD / GitOps (Helm + Argo CD)

```mermaid
flowchart LR
    hub[(Docker Hub)]
    charts[(Git: Helm charts<br/>+ values per env)]

    subgraph cluster[EKS]
        argocd[Argo CD<br/>auto-sync + self-heal]
        updater[Argo CD Image Updater]
        apps[Frontend + Backend<br/>Deployments]
    end

    updater -->|watches new tags| hub
    updater -->|writes new tag| charts
    argocd -->|pulls desired state| charts
    argocd -->|applies| apps
    argocd -.->|drift? put it back| apps
```

**Why GitOps:** Git is the single source of truth. Nobody runs `kubectl apply` by hand;
you change Git, and Argo CD makes the cluster match. Undoing a release is a Git revert
or `argocd app rollback`.

---

## 6. Observability and alerts

```mermaid
flowchart LR
    subgraph cluster[EKS]
        apps[App pods] -->|/metrics| prom[Prometheus]
        nodes[Nodes + K8s events] --> prom
        prom --> graf[Grafana dashboards<br/>cluster, app, security]
        prom --> am[Alertmanager]
    end
    am --> slack([Slack])
    am --> email([Email])
```

Example alert rules from the plan: pod CPU/memory > 85%, node not ready,
CrashLoopBackOff / OOMKilled spikes, HTTP 5xx rate > 5%. Prometheus and Grafana
are installed with Helm, through Argo CD, like everything else.

---

## 7. How it maps to the plan

| Plan item | Where on the diagram |
|-----------|----------------------|
| 1.1 VPC, subnets, route tables, gateways | Section 2 |
| 1.1 Remote state (S3 + DynamoDB) | Sections 1 and 4 |
| 1.2 EKS Auto Mode, Ingress, HPA, security groups | Section 3 |
| Phase 2 CI (tests, Trivy, SonarQube, Docker Hub) | Section 4 |
| Phase 2 CD (Helm, Argo CD, Image Updater) | Section 5 |
| Phase 4 Prometheus, Grafana, alerts | Section 6 |
| Route 53 + ACM HTTPS, ALB, NetworkPolicies | Sections 1 and 3 |

## Official docs

- AWS VPC: https://docs.aws.amazon.com/vpc/latest/userguide/configure-subnets.html
- NAT Gateway: https://docs.aws.amazon.com/vpc/latest/userguide/vpc-nat-gateway.html
- EKS Auto Mode: https://docs.aws.amazon.com/eks/latest/userguide/automode.html
- EKS Auto Mode Ingress (ALB): https://docs.aws.amazon.com/eks/latest/userguide/auto-configure-alb.html
- EKS subnet requirements: https://docs.aws.amazon.com/eks/latest/userguide/network-reqs.html
- EKS Pod Identity: https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html
- Kubernetes HPA: https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/
- Kubernetes NetworkPolicies: https://kubernetes.io/docs/concepts/services-networking/network-policies/
- Terraform S3 backend: https://developer.hashicorp.com/terraform/language/backend/s3
- GitHub protected branches: https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-protected-branches/about-protected-branches
- Argo CD: https://argo-cd.readthedocs.io/en/stable/
- Argo CD Image Updater: https://argocd-image-updater.readthedocs.io/en/stable/
- Prometheus Alertmanager: https://prometheus.io/docs/alerting/latest/alertmanager/
- Mermaid diagrams on GitHub: https://docs.github.com/en/get-started/writing-on-github/working-with-advanced-formatting/creating-diagrams
