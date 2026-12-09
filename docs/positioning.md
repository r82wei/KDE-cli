# KDE-CLI: Positioning

[English](./positioning.md) | [繁體中文](./positioning.zh-TW.md)

> **Status:** draft (2026-12). This page states what KDE-CLI is, who it is for, and the bet it makes. It is meant to become the core of the README.

## In one sentence

**KDE-CLI lets a team, people and AI agents alike, work together around the same multi-service Kubernetes system.**

The system's environment, code and data are all described in one workspace. Every role starts the system with one command and works on its own part; agents can read it, operate it, and take part in development across all three axes. Any state can be saved, handed off and reset. Docker is the main thing you install.

## The problem

A team whose services run on Kubernetes has two common options for local development:

- **Docker Compose.** It is fast to start, but it is not the system you ship. Ingress, Services, mounted config and storage behave differently in production, so those problems show up late.
- **A local cluster built by hand.** Each person ends up with a different cluster, different tool versions and different scripts. Getting several dependent services running is folklore, not a file in Git.

AI agents make the second problem worse. An agent can write deployment scripts and create a cluster, but what it builds lives only in that one conversation: in another conversation, or with another model, the result may differ. Writing a skill makes it more consistent, but a skill is an instruction to the agent, not a guarantee. And no instruction, however good, can bring the system back to a known state after the agent breaks the data.

The tools that exist each cover one slice and serve one role: devcontainer gives developers their container, and Tilt and Skaffold give developers the build-and-deploy loop. None of them lets a whole team (developers, DevOps, QA, SRE, PMs and AI agents) get the same running system from the same description: the cluster, the services in it, the data they hold, and a way to bring all of it back to a known state.

## The idea: a system is environment × code × data

KDE-CLI describes a running system along three axes and pins each one:

| Axis | What it is | How it is pinned |
|---|---|---|
| **Environment** | Cluster type, tool versions, per-project pipelines and config | Files in the workspace Git repo |
| **Code** | The project repositories | Git commits |
| **Data** | The contents of each project's persistent volumes | Content-addressed OCI artifacts (`kde proj data`) |

A **workspace** is a Git repo that holds environments, and each environment holds projects:

```
<workspace>/
├── kde.env                        # tool versions, workspace-wide config
└── environments/<env>/
    ├── k8s.env                    # cluster type and settings
    └── namespaces/<project>/      # one project = one namespace
        ├── project.env            # project config: repo, images, pipeline, mounts, data
        ├── build.sh, deploy.sh …  # stage scripts, each run in a container
        └── <repo>/                # the code, mounted into the pod for hot reload
```

The aim is that **one workspace commit is enough to rebuild the whole system.**

## How teams work with it: distributed and centralized

A workspace supports two ways of working together:

- **Distributed:** everyone starts the same system from the same workspace on their own development machine, and changes are synced through Git.
- **Centralized:** the workspace lives on one shared host, and everyone opens the folders of the projects they work on through code-server, collaborating on the same running system. This is limited to internal teams that trust each other (see "Who it is not for").

Workspaces can be merged or split at any time. Each project is a self-contained directory in the workspace: to split a team, create a new workspace and move the project directories into it; to merge, move the projects back into one workspace.

Either way, every role starts from the same system and works on its own part:

| Role | What they do on the system |
|---|---|
| Developers | Write code; changes reach the pod through hot reload |
| DevOps | Adjust the environment, pipelines and infra config |
| QA | Test, and hand the data state behind a bug to developers |
| SRE / Ops | Operate and monitor the system in their own environment |
| PMs | Ask an AI agent to read the workspace to understand the system's architecture and progress |
| AI agents | Read and operate the environment, code and data through `kde`, taking part in every stage of the SDLC |

People usually split the work by axis, but an agent can cross all three. For example, it can restore the data QA handed over, reproduce the bug, change the code, adjust `project.env`, run the pipeline to verify, and save the result to hand back. That takes three things together: a system it can read (it is all files), a system it can operate (a small, fixed set of commands that run non-interactively), and a way back when it breaks something (save and reset).

## What it does today

- **Environments:** create, start, stop and remove Kind or K3D clusters, or connect to an external cluster through a kubeconfig. Each command uses only that environment's own kubeconfig, never the host's `~/.kube/config`.
- **Projects and pipelines:** each project is a namespace with a pipeline of Bash stages, and each stage runs in a container image you choose. It supports partial runs (`--only`, `--from`, `--to`), manual stages, allowed failures and a debug shell.
- **Deployment logic shared with production CI/CD:** stage scripts can source a deployment script from the project repo, so KDE and tools such as GitLab CI deploy with the same Helm chart, changing only the variables and where the image comes from. You deploy in development the same way you deploy to production, and changes to CI/CD can be verified locally first. See [the CI/CD pipeline docs](core/cicd-pipeline.md#和正式環境的-cicd-共用部署腳本) for the pattern and its constraints (in Traditional Chinese).
- **Hot reload without image rebuilds:** on Kind or K3D, project code is mounted into the pod through a persistent volume. A file watcher in the pod picks up edits made on the host.
- **Data you can save and restore:** `kde proj data` saves a project's volume data as an OCI artifact, keeps it locally, optionally pushes it to a registry, and restores it by digest.
- **Reset to the committed state:** `kde reset` returns an environment directory to exactly what the workspace commit describes.
- **Integrated tools, all containerized:** k9s, Headlamp, Kubernetes Dashboard, Telepresence, port exposure, ngrok and Cloudflare Tunnel, and code-server (optionally with AI coding agents installed).
- **Built for agents as well as people:** commands run non-interactively (`--no-tty`, `-y`), and a Claude Code skill (`kde claude-skill`) teaches agents to operate the workspace.

## Who it is for

KDE-CLI splits a system into three dimensions: environment, code and data. Below are a few common situations for each of these dimensions, and for collaboration across them. KDE-CLI is most valuable when **more than one** dimension is causing you pain; if only one is, a specialized tool is usually a better fit.

**Environment: not everyone runs the same system**

- New team members need days, and help from others, to get the services running.
- You use Compose locally, so problems with Ingress, Services or volumes only show up just before release.
- Everyone's cluster, tool versions and scripts are different.

**Code: changes take too long to show up**

- Changing one line means rebuilding an image and redeploying.
- Several interdependent services have to be changed and tested together.

**Data: state can't be reproduced or handed off**

- A bug report comes with a long list of reproduction steps instead of the state itself.
- Every test round starts by cleaning up what the previous round left behind.
- An experiment, or one attempt by an AI agent, breaks the data, and there is no way back to a known state.

**Collaboration: every role pieces together its own system**

- When the environment or a pipeline changes, the news travels through docs and word of mouth, and everyone rebuilds the system on their own.
- A PM who wants to know what the system looks like now, or how far along it is, has to ask a developer.
- SRE or DevOps want to try new config, monitoring or pipelines, but have no system they can safely break.
- You want an AI agent to help, but it can only reach the code, not the environment or the data.

These situations may fall on developers, DevOps, QA, SRE and PMs separately, or all on the same person.

**Prerequisites:**

- Your services run on Kubernetes in production.
- On your development machine or shared development host, you accept that KDE-CLI mounts the Docker socket into its tool containers (Docker-outside-of-Docker). This affects only the machines used for development, not production.

## Who it is not for

- **Projects that don't target Kubernetes.** Docker Compose or a devcontainer is simpler.
- **A single service with a stateless loop.** Tilt or Skaffold alone will serve you better.
- **Use as production CI/CD.** KDE's pipeline is for development and does not replace GitHub Actions, GitLab CI or Argo CD. The two can share the same deployment scripts and Helm chart, though; see "What it does today".
- **Multi-tenant platforms that need accounts and access isolation.** KDE has no accounts or access control. Centralized use suits only internal teams that trust each other: because the Docker socket is mounted into tool containers, anyone who can use code-server effectively has full control of that host.
- **Development machines that forbid Docker socket access.**

## How it relates to other tools

**Capabilities:**

| | Cluster lifecycle | Tools in containers | Build/deploy loop | Dev container / IDE | Multi-project workspace | Data snapshots |
|---|---|---|---|---|---|---|
| devcontainer | – | ✓ | – | ✓ | – | – |
| DevPod | – | ✓ | – | ✓ (local, K8s, cloud) | – | – |
| Tilt | – | – | ✓ (best-in-class UI) | – | partial | – |
| Skaffold | – | – | ✓ (also in CI) | – | profiles | – |
| Coder | – | ✓ | – | ✓ (centrally managed workspaces) | – | – |
| Okteto | – | ✓ | ✓ | ✓ (dev containers in the cluster) | ✓ (manifest) | partial (platform) |
| **KDE-CLI** | ✓ | ✓ | ✓ (Bash stages) | ✓ (code-server) | ✓ | ✓ |

**How teams work together, and what it needs:**

| | How teams work together | What it needs |
|---|---|---|
| devcontainer | Each person locally | Docker |
| DevPod | Each person, locally or remotely | Docker, or a cloud / K8s account |
| Tilt, Skaffold | Each person against a cluster | An existing cluster |
| Coder | A central platform with accounts, permissions and audit | A control plane plus infrastructure for workspaces |
| Okteto | A shared cluster, one environment per person or per PR | A K8s cluster plus the Okteto platform |
| **KDE-CLI** | Distributed (synced through Git) or centralized (internal teams that trust each other) | Docker |

KDE-CLI is not better than these tools at their own slice. Its bet is on the **whole**: one convention covering everything from an empty machine to a running, saved and resettable multi-service system that the whole team shares. These tools can also be used together; for example, a project can run Tilt inside a KDE environment.

Coder and Okteto are closest to KDE's collaboration scenarios, and both are also building environments for AI agents. The differences:

- **They are platforms; KDE is a tool.** They have accounts, permissions, cost controls and audit, which suits organizations that need governance, but someone has to set them up and run them. KDE needs no platform team, at the cost of having no access control.
- **They center on the developer's workspace; KDE centers on the whole system.** That includes the cluster itself, every project's services, and saving and restoring data.

Internal developer portals such as Backstage work at a different level: they catalog services and docs but do not provide a running system, and they can be used alongside KDE.

## The bets

These are the opinions KDE-CLI holds on purpose. They are what make it useful to some teams and the wrong choice for others.

1. **Develop against real Kubernetes locally, and deploy the same way you deploy to production.** Parity with production is worth the extra weight compared with Compose.
2. **Conventions over configuration.** The workspace layout, the order in which env files are loaded, and where volumes live are decided for you.
3. **Scripts over DSLs.** Pipeline stages are plain Bash in a container you choose, not Starlark or YAML schemas.
4. **Data is part of the system.** It is not an afterthought to rebuild by hand.
5. **Agents are participants, and they need a stable, resettable world more than smarter commands.** When environment, code and data can all be read, operated and restored through one small, fixed set of commands, an agent can take part in every stage of the SDLC. That is safer and cheaper than letting an agent improvise against raw Kubernetes.

## Research directions

KDE-CLI is also an experiment in what a development environment for AI agents should look like. The design decisions are recorded as ADRs in [`docs/adr/`](adr/). These are the open questions we are working on:

- **Fully pinning a system:** record code commits next to data digests, so that a single workspace commit pins all three axes.
- **Multi-project systems:** declare dependencies between projects, deploy them in order, and take snapshots of a whole environment rather than one project.
- **Checkpoint and rollback for agents:** a lightweight, non-interactive save and restore loop that wraps an agent's attempt.
- **Disposable system packages:** ship a whole system (environment, code and data) as one image that anyone can start with `docker run` (ADR-0005, draft).
- **Snapshots without downtime:** pre-save hooks that dump databases so services don't have to stop.

## Known gaps

- "Docker is the only requirement" is not fully true yet. The host also needs `git`, `envsubst`, `openssl` and GNU coreutils. Removing these is planned.
- The README is available in English, but CLI messages, code comments and the detailed docs under `docs/` are in Traditional Chinese. English user-facing text is planned before a wider release.
- Centralized use has no access control. Everyone on the shared host can operate every project, and because the Docker socket is mounted into tool containers, anyone who can use code-server effectively controls the whole host. For now it suits only internal teams that trust each other.
- The CLI is implemented in Bash. That keeps it dependency-free, but larger changes are harder to make.

## License

Apache License 2.0.
