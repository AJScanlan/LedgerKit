# The self-hosted CI runner

LedgerKit's CI can run on Alexander's Mac, because GitHub's hosted `xcode-27` jobs often fail
with "The job was not acquired by Runner of type hosted". It is a stopgap until there is an
economical hosted runner. [TOOLCHAIN.md](./TOOLCHAIN.md#ci) covers what the jobs do.

## What protects the Mac

This repo is public, so a fork's pull request can edit `ci.yml` to ask for this Mac. The
condition in `runs-on` is therefore routing, not protection. Three limits outside the repo are
the protection:

1. **GitHub holds outside contributors' workflow runs** until Alexander approves them.
2. **`.github/scripts/check-runner-job.sh`** refuses any job that AJScanlan didn't trigger from
   this repo's own branches. The Mac runs an installed, root-owned copy before each job.
3. **The runner has its own macOS account**, `ledgerkit-ci`. It is not an administrator, has no
   credentials, and can't read other accounts' home folders once step 3 below is done.

These reduce the risk but don't contain it. Code that gets in once can stay in the account, and
can reach the internet and the home network.

The Mac also runs [Whisper](https://github.com/AJScanlan/whisper)'s CI. The two share the
hardware, Xcode and nothing else: each has its own account, runner and job check. They don't
queue behind each other, so both can run at once and compete for memory.

## Set up the runner

Merge this file and `ci.yml` to `main` first, and leave `CI_RUNNER` as `xcode-27` until the last
step. The Mac needs Xcode 27.3 or later in `/Applications`, with its license accepted, and
iOS runtimes for 27.0 and for 27.2 or later.

1. In the repo's settings, under Actions, General, require approval for **all external
   contributors**.
2. In System Settings, under Users & Groups, add a **Standard** user named `ledgerkit-ci`. Don't
   sign it in to an Apple Account, GitHub or anything else.
3. Close the home folders to other accounts. macOS puts every local user in the `staff` group,
   which can read a home folder by default. Sign in to `ledgerkit-ci` once so that its folder
   exists, then run this from your own account.

   ```bash
   sudo chmod 700 ~ /Users/whisper-ci /Users/ledgerkit-ci
   ```

4. From the root of an up-to-date `main` checkout, install the job check where the runner's
   account can't change it.

   ```bash
   sudo install -d -o root -g wheel -m 755 /usr/local/libexec/ledgerkit
   ```

   ```bash
   sudo install -o root -g wheel -m 755 .github/scripts/check-runner-job.sh /usr/local/libexec/ledgerkit/
   ```

5. Switch to `ledgerkit-ci` with fast user switching. In this repo's settings, under Actions,
   Runners, choose New self-hosted runner, macOS, ARM64. In a terminal in that account, run the
   download, checksum and extract commands it shows.
6. Before you configure the runner, point it at the job check. Run this in the runner's folder.

   ```bash
   echo 'ACTIONS_RUNNER_HOOK_JOB_STARTED=/usr/local/libexec/ledgerkit/check-runner-job.sh' >> .env
   ```

   Check that the line is there. If this prints nothing, the Mac refuses no jobs, so don't start
   the runner.

   ```bash
   grep ACTIONS_RUNNER_HOOK_JOB_STARTED .env
   ```

7. Run the `./config.sh` command from the same page, adding
   `--name ledgerkit-mac --labels ledgerkit-mac`. Skip the page's last command, `./run.sh`: it
   runs only until its terminal closes, and the service in step 9 replaces it.
8. Check that this account has an iPhone simulator on iOS 27.0 and one on iOS 27.2 or later.
   Each account has its own simulators, and the simulator job fails without both.

   ```bash
   xcrun simctl list devices available
   ```

9. Install and start the runner's service, which also starts each time `ledgerkit-ci` signs in.

   ```bash
   ./svc.sh install && ./svc.sh start
   ```

   Then run `./svc.sh status`. Under "Started:", the first item must be a number. A `-` there
   means that the service isn't running. In that case, or after any change to `.env`, run
   `./svc.sh stop && ./svc.sh start`.
10. Switch back to your own account and leave `ledgerkit-ci` signed in. After a restart, sign in
    to it once.
11. From your own account, send trusted jobs to the Mac.

    ```bash
    gh variable set CI_RUNNER -R AJScanlan/LedgerKit --body ledgerkit-mac
    ```

Then check it before you rely on it:

- Re-run a `CI` job. Its "Set up runner" step says `This Mac accepted the job.` If that line is
  missing, stop the runner: nothing on the Mac is refusing jobs.
- Prove a refusal. Install a copy of the check with `owner` set to another name, then re-run a
  job. It must fail within seconds, with every later step still pending. GitHub shows no reason,
  because the check kills the process that would send it. Then install the real check again.

## Keep it safe

- **Never approve a fork's workflow run without reading its diff**, above all `.github/`,
  `Package.swift` and `Tests/`.
- After `check-runner-job.sh` changes on `main`, repeat step 4. The installed copy doesn't
  update itself.
- Job logs are public, and they show the Mac's name.
- A job waits while the Mac is asleep, off or signed out of `ledgerkit-ci`. GitHub drops it after
  24 hours.

## Stop using it

Send jobs back to hosted runners, which needs no commit:

```bash
gh variable set CI_RUNNER -R AJScanlan/LedgerKit --body xcode-27
```

To remove the runner for good, also run `./svc.sh stop && ./svc.sh uninstall` in its folder and
remove it in the repo's Runners settings.
