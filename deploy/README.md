# Deploy

The deployment pipeline, one ritual for every target: the micro, STUDIO, and the QA machine when it
exists. The user, 2026-11-30: "build a ci/cd deployment pipeline where we could target micro and studio
and later soon hopefully the super computer QA machine ... fold this work under Media.Local in a folder
called deploy and we will move it soon" -- to Media.Deploy, once that repository exists.

## What it is

`pipeline.sh` wraps each target's own deploy script in Media.Docker. It doesn't replace them. The scripts
still install the images, run the migrations they list, and verify. The pipeline adds the same stages in
front of every target, and each stage can run alone:

| Stage | Does | Changes anything? |
|---|---|---|
| plan | Shows what runs on the target, what Media.Docker pins, and what this run would deploy | No |
| preflight | Checks the target answers over 10.0.4.x and every image's commit or tag is on origin | No |
| build | Builds each `media/*` image the laptop lacks, from a clean worktree at its commit or tag | Local images only |
| pin | Sets the target's ecosystem files and the script's `IMAGES` to this run's images | Files only; no commit |
| schema | Compares the target's schema with Media.Schema; stops if the target is behind | No (read-only) |
| deploy | Runs the target's script; needs `--yes`, and the pins committed and pushed | Yes |
| verify | Runs the script's verify mode and shows the running images | No |

```bash
deploy/pipeline.sh micro plan
deploy/pipeline.sh studio all --web da5f3f5            # plan, preflight, build, pin, schema; then stops
# write the release paragraph in the script's header, commit under a DOCKER story, push
deploy/pipeline.sh studio deploy verify --yes          # on the user's go
deploy/pipeline.sh micro build pin schema --release v1.8.5.1694 --web da5f3f5
```

Targets are `targets/<name>.env`. Each file gives the host, key, remote shell, ecosystem folder,
deploy script, and migration style. A new machine is a new file plus its ecosystem in Media.Docker.

## The rules it keeps

- **Internal network only:** a target whose host isn't 10.0.4.x is refused (the user, 2026-11-27).
- **Committed code only:** images come only from commits and tags already on origin, built in a clean
  worktree, never from the working copy.
- **No database backups:** the pipeline takes none, ever, without the user's go (2026-11-07). The schema
  stage only reads.
- **No migrations here:**
  - the micro's are applied by hand, with the user's go;
  - STUDIO's are its script's re-runnable list, and the schema stage says when that list is behind;
  - STUDIO never takes Scylla 000022-000025.
- **Deploys need the go:** the deploy stage refuses without `--yes`.
- **No silent commits:** a pin is committed under a DOCKER story, by a person, until the user decides
  otherwise.
- **STUDIO sign-out:** a web deploy to STUDIO signs everyone out, and plan says so.

## Proven on 2026-11-30

- micro and studio, plan, preflight and schema: both on api/worker v1.8.5.1694 and web da5f3f5, with
  their schemas complete.
- micro, build and pin: built `media/web:aada2dc` from a clean worktree and pinned it. Then reverted:
  the pin undone and the image removed.
- micro, verify: all checks passed, 0 emails.
- Refusals:
  - deploy without `--yes`;
  - the qa target, not yet enabled;
  - a host off 10.0.4.x (by design; not exercised).
- Not yet run through the pipeline: a real deploy. Today's deploys (DOCKER-116 to STUDIO, DOCKER-117 to
  the micro) ran through the scripts directly, before the pipeline existed.

## Decisions waiting (the user's)

1. **Where Woodpecker runs.** The micro is the likely machine. It already runs Plane, Infisical and the
   voice services, and its capacity for image builds hasn't been measured; the answer could be a second
   micro (the woodpecker-deploys notes).
   Measured idle, 2026-11-30: 6 cores, load 1.3; 31 GiB memory, 11 used, 19 available; 841 GB of
   1 TB disk free; 25 containers. The largest are speaker-id at 3.5 GiB, CDC at 1.2 GiB, kafka_connect at
   1.0 GiB and Infisical at 0.9 GiB, and Plane's 8 containers use about 1.9 GiB together. Memory and disk
   leave room for a Woodpecker server and agent. A web image build on 6 cores, while voice is in use, is
   what still needs measuring.
2. **How Woodpecker hears about a change.** The repos are on GitHub. A push-triggered pipeline needs
   GitHub to reach Woodpecker: a public URL, which means a Cloudflare tunnel, or polling. The draft
   avoids this: runs start by hand from Woodpecker's UI (`event: manual`).
3. **Whether the runner may commit.** Today each pin is committed by a person under a DOCKER story.
   The draft's pin step would commit with a story the run names.
4. **The micro's Scylla migration record.** It reads 25, while 000026 and 000027 were applied by hand.
   Should it be set to 27, so a future `migrate` doesn't try them again? (Both are IF NOT EXISTS, so a
   rerun would be harmless.) The record is golang-migrate's one row (version, dirty), and all three
   tables those migrations create are on the micro. The change is one batch:
   `BEGIN BATCH INSERT INTO media_organizer.schema_migrations (version, dirty) VALUES (27, false);
   DELETE FROM media_organizer.schema_migrations WHERE version = 25; APPLY BATCH;`
5. **The QA machine** (T5820): its wired address, key and ecosystem. `targets/qa.env` waits, disabled.
6. **Ledger and MEDIA-65.** Web-only deploys skip the ledger today, and the release story is written by
   hand. A `record` stage could file both.

`woodpecker/deploy.yml` is a draft of the Woodpecker side. It isn't installed anywhere.
