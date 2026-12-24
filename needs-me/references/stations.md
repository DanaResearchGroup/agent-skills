# Look at a station

Look only at a machine where your own record names a session or a run: a dispatch, a station row, a
run folder. With no such record, make no call there. The seat whose job is the stations looks at
all of them.

`factory-machine get PEERS` prints the machine list. `NAME` below is the ssh name of one account on
one station, from this machine's own station list (the owner's file for the `factory-machine`
skill). A station with no such row is `not read`: do not guess a name. When `get PEERS` fails, all
are.

Each call works only as ONE standalone Bash call: no pipe, `;` or `$(…)` on this side, and the
options after the host name. Copy the text as it stands and change only `NAME`, `SESSION` and
`PANE_ID`. When your permission layer refuses a call, that machine is `not read`: try no other form.

A look never sends a key, and never starts or stops a server or a session.

## One screen

One call for each session of yours there. `SESSION` and `PANE_ID` come from your plane's own record
of that session (for a Persona, from the record of a plane in its scope). Run no `herdr` list
command there to find them: a session with no pane ID on record is `not read`.

```bash
ssh NAME -o BatchMode=yes -o ConnectTimeout=6 'timeout 5 ~/.local/bin/herdr --session SESSION pane read PANE_ID --source visible --lines 40'
```

A good read is exit 0 with a screen. Anything else is `not read`: the machine is off, the network or
the sign-in failed, herdr hangs, or the pane is gone. It never means that nothing waits there.

- The owner records of this machine do not cover a station: its pane IDs can be the same as yours.
  When the screen shows the work of another seat, the pane changed hands: it is `not read`, and you
  write nothing of it.
- A session that the wall list of the machine you type on (the `session-lane` skill's) covers is a
  count: open no screen of it.
- A session on OL is a count only: no name, no screen.

Judge the screen by the table in [the screens](screens.md). You cannot free a session there: only
the owner's hands can, which is one of the seven. So each kind that you would free first here is a
line now, a menu that you could answer here too, and the mandate test keeps it. Only a usage limit
that resets within a day is not. **Where** starts with the machine and the account, then the name
that your record gives the session.

## Agent processes, also outside herdr

On each machine that you look at, make this call too, whatever the screen call gave, also when your
record names only a run. A login on LMF sees all its accounts, so one call covers it.

```bash
ssh NAME -o BatchMode=yes -o ConnectTimeout=10 'uname -n; date -u "+%FT%TZ"; ps -eo user=,pid=,etimes=,tty=,comm=,args= | awk "{a=\$6; b=\$7; sub(/.*\\//,\"\",a); sub(/.*\\//,\"\",b); if (a ~ /^(claude|codex|herdr|tmux)/ || (a==\"node\" && b ~ /^(claude|codex)/)) {n++; print \$1, \$2, \$3 \"s\", \$4, a}} END {print \"agent processes:\", n+0}"'
```

A good read is exit 0 AND a last line `agent processes: N`; anything else is `not read`, never 0.
`N` also counts `herdr` and `tmux`, so it is not a number of sessions. The call prints no arguments,
because they can hold a prompt. The clock of a station can be wrong: use the age column, not its
time of day.

An agent process of your plane's account that no record of yours explains is one item for the owner,
by account and age, which §2 cuts as any other. Write nothing of the processes of other accounts.

## The last line of the reply

For each machine that you looked at, write the number of sessions whose screen you read. What gave
no good read goes after `not read:`, by machine, account and session; a walled session, and one on
OL, only as a count by machine. A machine with no good read at all stands only there, with no
number.
Each other machine of the list is `<machine>: not looked at (no record of ours there)`.
