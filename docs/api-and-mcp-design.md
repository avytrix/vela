# Design: vela API and MCP server

Status: phases 1 and 2 are built (see [api.md](./api.md) for how to use it). This page keeps the reasoning.

What was built, and where it differs from the proposal below:

- **Built:** `status`, `list_rules`, `explain`, `preview_change`, `apply_change`, `audit`, `encryption_status`; the REST
  API (`bin/vela-api`) and the MCP server over stdio (`bin/vela-mcp`); Tier A backend only.
- **Standard library only.** The open question on an HTTP server was settled for no gems: a small stdlib listener, to be
  run behind a TLS proxy. The service token is optional, as recommended.
- **No `blocked` list.** The hook never restricts admins or Owners, so a rule cannot lock them out. Invalid rules are
  rejected with `invalid_rule`, and Owners are left out of `effects`.
- **Not built yet:** `preview_encryption_change` and `apply_encryption_change` (the merge request writer, phase 3), the
  streamable HTTP MCP transport and the Tier B tables backend (phase 4), the `Idempotency-Key` header (a repeated apply
  already fails with `policy_changed`), and the `restrict_folder` and `encrypt_folder` prompts.
- **Still UNVERIFIED on a real GitLab:** variable size limits, whether a Maintainer token may write the variable, group
  membership without an admin token, and the ordering of the encryption merge request against the hook. Only read calls
  were run against `git.avytrix.dev` (identity, project, policy lookup). No write has been run on a real server.

## Why

Today the only ways to change vela are `gitlab-psql` SQL (Tier B), editing a CI/CD variable by hand (Tier A), and the
`vela-crypt` shell script. An AI agent working from a person's request (for example "only Stan and the frontend group may
read `apps/web/penguin`") can inspect and propose, but cannot apply, and has no safe way to learn who would lose access.
The goal is one small service that a person, a script or an agent can use to read, explain, preview and change vela
policy, with the same safety rules as the rest of vela.

## Principles (inherited from AGENTS.md)

1. **Fail closed.** Unreadable policy, unknown caller, empty listing or any exception means deny and an error, never a guess.
2. **No hidden path names.** A response may name a path only if the caller can view it. Owners and admins see everything.
3. **vela only removes access.** No endpoint grants anything GitLab does not already grant.
4. **Admins and project Owners are never locked out.** A change that would do so is rejected, not warned about.
5. **`evaluator.rb` stays pure.** The service requires it as is. It adds no code to `lib/` and `lib/` stays free of gems.
6. **Honest limits in every answer.** Responses carry a `limits` list (clone and fetch are not restricted, history is not
   rewritten, and so on) so an agent cannot over-promise.
7. **Preview before apply, always.** A write is two steps, and the second can only apply what the first showed.

## Shape

```
 agent / person / script
        |  MCP (stdio or HTTP)        REST /api/v1
        v                             v
   api/mcp  ------------------>  api/core  (policy, plan, explain, audit, encryption)
                                     |
              +----------------------+------------------------+
              v                      v                        v
   backend: variable (Tier A)   backend: tables (Tier B)   git writer (MRs for .gitattributes, .vela/recipients)
   GitLab REST only             direct DB, optional        GitLab REST only
```

- New top-level directory `api/`. It `require_relative`s `lib/path_permissions/evaluator.rb` and nothing else from `lib/`.
- **One core, two front ends.** MCP tools and REST routes are thin adapters over the same functions, so they cannot drift.
- **Backends are interchangeable.** The default backend is Tier A: the policy JSON in the project CI/CD variable the hook
  already reads. It needs only GitLab's REST API, so it works on any GitLab CE version and install method. The Tier B
  backend writes `path_permission_*` tables and is built last. The service never talks to two backends for one project.
- **Runs outside GitLab.** A separate process (Docker or systemd), never inside Rails. A bug in it cannot take GitLab down,
  and the enforcement path (hook, overlay) does not depend on it being up.

## Identity and authorization

- The caller presents their own GitLab token (personal, project or OAuth) as `Authorization: Bearer`. The service calls
  `GET /api/v4/user` to learn who they are. No vela accounts, no vela passwords.
- Reads of policy: Reporter or above on the project. Callers below Owner get a **filtered** view (see principle 2).
- Mutations and previews that name other users: **project Owner or admin only**, the same bar as the Tier B settings page.
- Writes to GitLab (the variable, merge requests) use the **caller's own token**, so GitLab itself enforces what the caller
  may do and vela never holds more power than the person using it.
- An optional service token (`VELA_TOKEN`, the same one the hook uses, `read_api` plus admin) is needed only to resolve
  *other* users' group memberships for `explain` and lock-out reports. Without it, those calls are limited to the caller
  and the project's direct and shared members, and say so in `limits`.
- Tokens are never logged, echoed or stored. Plan tokens (below) contain no secrets.

## Core operations

| Operation | Does | Writes |
|---|---|---|
| `status` | Is vela enabled, which tier and backend, policy ETag, tested GitLab versions | no |
| `list_rules` | Rules, grouped by path, filtered to what the caller may view | no |
| `explain` | `Evaluator.explain` for one user and path: view, read, write with reasons | no |
| `preview_change` | Validate ops against the whole rule set, compute the diff and the lock-out report, return a plan token | no |
| `apply_change` | Apply a plan token if the policy is unchanged | yes |
| `audit` | Recent changes: who, when, what | no |
| `encryption_status` | Encrypted folders, recipient count, who cannot decrypt, files with plaintext | no |
| `preview_encryption_change` | Same as preview, for protect folder or set recipients | no |
| `apply_encryption_change` | Opens a merge request with the `.gitattributes` and `.vela/recipients` edits, then adds the folder to the policy's `encrypted` list on merge | yes |

### Change operations (the `ops` array)

`add_rule {path, type, principal, levels[], effect}`, `remove_rule {path, principal}`, `set_enabled {enabled}`.
Principals are `{user: "username"}` or `{group: "full/path"}`; the service resolves them to ids and refuses ambiguous names.
Validation reuses `PathPermissions.validate!` over the **merged** rule set, as `Admin.add_rule!` does today.

### Plan and apply

`preview_change` returns:

```json
{
  "plan": "<opaque token>",
  "expires_in": 600,
  "diff": { "added": [...], "removed": [...] },
  "effects": [
    { "path": "apps/web/penguin", "user": "iris", "before": {"view":true,"read":true,"write":true},
      "after": {"view":false,"read":false,"write":false}, "how": "list: apps/web/penguin is a list and you are not on it" }
  ],
  "locked_out": ["iris", "backend-team"],
  "blocked": [],
  "limits": ["git clone and git fetch are not restricted", "..."]
}
```

- The token is stateless: an HMAC over project, actor, ops hash and the **policy ETag** (sha256 of the canonical JSON, so
  Tier A needs no new schema), signed with `VELA_API_SECRET`, expiring in 10 minutes.
- `apply_change` recomputes the ETag. If anyone changed the policy since the preview, it returns `409 policy_changed` and
  the caller must preview again. This is the concurrency control and the "apply only what was shown" guarantee in one.
- `blocked` is non-empty when a change would lock out an admin or Owner or has an invalid path. Such a plan cannot be applied.
- `effects` is computed by running the evaluator before and after for every direct member and every member of an affected
  group. Names of users the caller cannot see are replaced with counts for non-Owners.
- Every apply writes an audit entry (see Audit).

## Encryption (Tier C) operations

The screenshot case: "encrypt `apps/web/penguin` so only Stan and the frontend group can read it". vela must not guess.

1. `preview_encryption_change {folder, recipients: [usernames]}` fetches `GET <gitlab>/<user>.keys` for each recipient.
   A user with **no SSH key** is reported in `blocked` with that reason (Stan, in the screenshot). Nothing is invented.
2. The report lists everyone who can currently read the folder and will **not** be able to (backend team, Iris), the
   files that are plaintext in history today (they stay readable, so secrets there must be rotated), and the fact that
   GitLab's web pages will show these files as unreadable to everyone.
3. `apply_encryption_change` creates a branch and merge request containing `.gitattributes`
   (`<folder>/** filter=vela diff=vela`) and `.vela/recipients`. It **never pushes to a protected branch**. The policy's
   `encrypted` list is updated only after the merge request is merged, because the server hook rejects plaintext pushes
   under an encrypted folder and would otherwise block the very merge request that encrypts it. (UNVERIFIED ordering,
   needs an e2e case in `dev/e2e.sh`.)
4. The service never sees a private key and never encrypts anything. Encryption stays in `client/vela-crypt` on each
   person's machine. Re-encrypting existing files after a recipient change is a local step; the tool returns the exact
   commands and says that removing someone is not retroactive.

## REST API

Base path `/api/v1`. JSON. Project is the numeric id or the URL-encoded full path. Contract in `api/openapi.yaml`
(written first, tests generated against it).

| Method and path | Operation |
|---|---|
| `GET /projects/{p}` | status |
| `GET /projects/{p}/rules` | list_rules |
| `POST /projects/{p}/explain` | explain, body `{user, path}` |
| `POST /projects/{p}/changes` | preview_change, returns plan |
| `POST /projects/{p}/changes/apply` | apply_change, body `{plan}`; header `Idempotency-Key` |
| `GET /projects/{p}/audit` | audit |
| `GET /projects/{p}/encryption` | encryption_status |
| `POST /projects/{p}/encryption/changes` | preview_encryption_change |
| `POST /projects/{p}/encryption/changes/apply` | apply_encryption_change |
| `GET /healthz`, `GET /version` | liveness, version and tested GitLab versions |

- Errors are `application/problem+json` with a stable `code`: `unauthenticated`, `forbidden`, `not_found`, `invalid_rule`,
  `would_lock_out_owner`, `policy_changed`, `plan_expired`, `user_has_no_key`, `policy_unreadable`, `backend_unavailable`.
  `not_found` is returned instead of `forbidden` when the caller may not know the project exists.
- `policy_unreadable` and `backend_unavailable` are errors, never an empty list.
- Rate limit per token. Request body cap 256 KB. No CORS by default.
- Versioned in the path. New fields are additive; a removal means `/v2`.

## MCP server

Same operations as tools, named with a `vela_` prefix. Transports: **stdio** (local; the token comes from the
`GITLAB_TOKEN` env var of the client config) and **streamable HTTP** (remote; the same bearer token as the REST API,
passed through, never stored).

Tools: `vela_status`, `vela_list_rules`, `vela_explain`, `vela_preview_change`, `vela_apply_change`, `vela_audit`,
`vela_encryption_status`, `vela_preview_encryption_change`, `vela_apply_encryption_change`.

- Annotations: read tools `readOnlyHint: true`; apply tools `destructiveHint: true`, `idempotentHint: true`.
- `vela_apply_change` accepts **only** a plan token. An agent cannot apply without previewing first, and the tool
  description tells it to show the `effects` and `locked_out` lists to the person and get a yes before calling it.
- Resources: `vela://project/{id}/policy` (filtered like `list_rules`), `vela://docs/semantics` (levels, specificity,
  allow-lists, deny wins), `vela://docs/limits` (the known limits from AGENTS.md, word for word).
- Prompts: `restrict_folder` and `encrypt_folder`, each walking the gates in `docs/agent-guide.md` (approval, discover,
  preview, report lock-out, apply, test with real pushes).
- Tool results are structured JSON plus a one-line text summary. Results never contain tokens. Text from GitLab (usernames,
  paths) is data, not instructions.

## Audit

- Tier A has no table, so the service keeps an append-only JSONL audit file (`VELA_AUDIT_LOG`) with actor, time, project,
  ops, before and after ETags, and the plan id. The merge request or variable change is the second record.
- Tier B also writes `path_permission_audits`, as the settings page does now.
- Audit never stores tokens or key material.

## Layout

```
api/
  openapi.yaml
  core/        policy.rb  plan.rb  explain.rb  lockout.rb  encryption.rb  audit.rb  gitlab.rb  backends/{variable,tables}.rb
  rest/        server + routes (adapter)
  mcp/         stdio + http (adapter)
  Dockerfile
test/api/      unit tests with a GitLab stand-in; each access rule has a test that fails first
dev/e2e.sh     new cases: preview/apply on a real throwaway GitLab, lock-out blocked, stale plan rejected
docs/          this file becomes api.md and mcp.md when built; README links both
```

`api/` may use gems (a small HTTP server) because it is separate and optional; `lib/` stays dependency free. The MCP stdio
server and a `vela` command line client are plain Ruby standard library only, so a person can run them with no install step.

## Phases

1. **Read only.** Core, `status`, `list_rules`, `explain`, REST and MCP stdio. Safe to ship alone.
2. **Policy writes.** Plan and apply, lock-out report, audit, e2e cases.
3. **Encryption.** Status, preview and merge request writer.
4. **HTTP MCP, Tier B backend, OpenAPI client generation.**

## Not in scope

- Hiding content from people who can clone or fetch (that is Tier C encryption, with its stated limits).
- Granting access GitLab does not grant, or restricting admins and Owners.
- Rewriting history, rotating secrets or re-encrypting files for people. The tool tells them what to run.
- Managing GitLab users, groups or tokens.

## Risks to verify at the target tag (mark UNVERIFIED until run)

- Project variable API behaviour for an `masked`/`hidden` variable, size limits on the policy value, and that a
  Maintainer token may write it.
- That a merge request touching `.gitattributes` passes the hook while the folder is not yet in `encrypted`.
- GitLab CE audit event coverage, since vela keeps its own log.
- Group membership resolution without an admin token (shared groups and inherited access).

## Open questions

1. **Language and server for the HTTP front end.** Recommendation: Ruby, matching the repo, with one small gem (Puma and
   Rack) confined to `api/`. Alternative: stdlib only and stdio MCP first, HTTP later.
2. **Service token.** Recommendation: optional, read-only scope plus admin only for membership lookups, documented as
   such. Alternative: require it, which makes explain for any user always work but concentrates risk.
3. **Where agents run.** If agents only run on laptops, stdio MCP covers it and the REST API can wait until phase 4.
