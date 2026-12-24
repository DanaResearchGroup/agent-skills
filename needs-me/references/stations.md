# Look at a station

`factory-machine get PEERS` prints the machine list. `NAME` below is one account on one machine:
`lmf1` and `lmf2` on LMF, `ol` on OL. A listed machine that has no `NAME` here is `not read`; when
`get PEERS` fails, all stations are.

Each call works only as ONE standalone Bash call: no pipe, `;` or `$(…)` on this side, and the
options after the host name. Copy the text as it stands and change only `NAME`, `SESSION` and
`PANE_ID`. When your permission layer refuses a call, that machine is `not read`: try no other form.

A look never sends a key, and never starts or stops a server or a session.

## The panes of every running session

One call per account:

```bash
ssh NAME -o BatchMode=yes -o ConnectTimeout=6 -o ServerAliveInterval=4 -o ServerAliveCountMax=2 'H=~/.local/bin/herdr; timeout 3 $H session list --json | { read -r j || exit 4; case "$j" in *\"running\":true*) ;; *\"sessions\":*) echo NO-SERVER; exit 3;; *) exit 4;; esac; echo "$j" | tr "{" "\n" | sed -n "s/.*\"name\":\"\([^\"]*\)\",\"running\":true.*/\1/p" | { r=4; while read -r n; do echo "SESSION $n"; if timeout 3 $H --session "$n" pane list </dev/null; then [ $r = 4 ] && r=0; else r=5; fi; done; exit $r; }; }'
```

| Exit                | Meaning                                           | Write                                  |
| ------------------- | ------------------------------------------------- | -------------------------------------- |
| 0                   | every running session was read                    | the panes                              |
| 3, with `NO-SERVER` | machine read, no server runs                      | `no server`                            |
| 4                   | herdr is missing, hangs, or gave no list          | `not read`                             |
| 5                   | at least one session was not read                 | the panes, and `not read` for the rest |
| 255 and any other   | machine off, no network, sign-in refused, unknown | `not read`                             |

`not read` never means that nothing waits there.

## One screen

```bash
ssh NAME -o BatchMode=yes -o ConnectTimeout=6 'timeout 5 ~/.local/bin/herdr --session SESSION pane read PANE_ID --source visible --lines 40'
```

- Open the screen only of a pane whose folder is in your own scope: your plane's folder or a
  worktree of it, whatever the workspace. Every other pane is a count.
- Filter the pane list by the wall list of the machine you type on (the `session-lane` skill's). A
  walled pane is a count.
- A pane on `ol` is a count only: no name, no screen.

Judge the screen by the table in [the screens](screens.md). You cannot free a session there: only
the owner's hands can, which is one of the seven. So each kind that you would free first here is a
line now, a menu that you could answer here too, and §2 keeps it. Only a usage limit that resets
within a day is not. **Where** starts with the machine and the account.
The pane list has no tab name: write the last part of the pane's folder.

## Agent processes, also outside herdr

Make this call too, whatever the pane call gave. A login on LMF sees all its accounts, so one call
covers it. Make one more for `ol`.

```bash
ssh NAME -o BatchMode=yes -o ConnectTimeout=10 'uname -n; date -u "+%FT%TZ"; ps -eo user=,pid=,etimes=,tty=,comm=,args= | awk "{a=\$6; b=\$7; sub(/.*\\//,\"\",a); sub(/.*\\//,\"\",b); if (a ~ /^(claude|codex|herdr|tmux)/ || (a==\"node\" && b ~ /^(claude|codex)/)) {n++; print \$1, \$2, \$3 \"s\", \$4, a}} END {print \"agent processes:\", n+0}"'
```

A good read is exit 0 AND a last line `agent processes: N`; anything else is `not read`, never 0.
`N` also counts `herdr` and `tmux`, so it is not a number of sessions. The call prints no arguments,
because they can hold a prompt. The clock of a station can be wrong: use the age column, not its
time of day.

An agent process with no herdr server beside it, for the same account, runs outside herdr: one line
for the owner, by account and age.

## The last line of the reply

For each machine, write the number of agent panes over its accounts, or `no server` when every
account said so. What gave no good read goes after `not read:`, by machine, account and session. A
machine that showed no pane and has an account with no good read stands only there, with no number.
Panes that you counted and did not open go there too, as a count:
`not read: 2 panes of other seats on LMF`. Only a station gets such a count: on this machine, other
seats' sessions stay out of the reply.
