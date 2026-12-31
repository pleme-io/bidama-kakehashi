@moduledoc """
tehai (手配) — which nix remote builders can take work right now: every declared machine checked, and only the live ones written where nix reads them.

nix reads its remote builders from a machines file (`builders = @<path>`).
Written by hand or by a system config, that file names machines whether
they are up or not, so a dead builder costs a TCP timeout on every
dispatch, and a builder switched off by hand ("offline") stays off after it
comes back. tehai separates the two facts: the DECLARED set (a machines
file, for example the one nix-darwin or NixOS renders to /etc/nix/machines)
is config; which of them are LIVE is measured, each time tehai runs.

One run: parse the declared file; for each machine, ssh to it with a short
timeout and ask its nix for a version; write the live machines, unchanged,
to the output with an atomic rename, so nix never reads a half-written list;
write a state file saying which are up, since when, and why not. A timer
(launchd's StartInterval, a systemd timer) runs it every few seconds.

A malformed line is refused alone, named in the state, and never takes its
valid siblings down with it.

Substituters get the same split when TEHAI_SUBSTITUTERS_DECLARED names a
file of URLs: an http one's `nix-cache-info` is read with a short timeout, an
ssh-ng one gets the builder probe (its store answers the worker handshake), and
the live ones are written as an `extra-substituters` line to a fragment
nix.conf includes, so a peer cache that is down costs no lookup.

    probe(probe_target, 2, "") #=> [false, "ssh could not be started: "]
"""

use("deeta", %i[as_json get_int get_str])
use("moji", %i[after_first before_first includes trim])

use(
  "retsu",
  %i[concat_lists contains find_first first is_empty last rest size take_n]
)

use("settei")

use("shisutemu", %i[last_nonempty_line read_or status_of stderr_of stdout_of])

use("tesuto", [:fresh_dir])

legacy_names("0.1.1", "th")

# ── the machines format ──────────────────────────────────────────────
# One machine per line, fields separated by spaces: URI, systems, SSH key,
# max jobs, speed factor, supported features, mandatory features, host key;
# "-" for an empty field. Blank lines and # comments are skipped.

@doc """
fields: the fields of one machines-file line, split on spaces or tabs, empty runs dropped.

    fields(" ssh://h\tx  - ") #=> ["ssh://h", "x", "-"]
"""
def fields(line)
  filter(
    (f) -> is_empty(f) == false,
    split(replace(trim(line), "\t", " "), " ")
  )
end

@doc """
meaningful?: a declared line is read only when it is neither blank nor a # comment.

    meaningful?("  # declared by nix-darwin") #=> false
"""
def meaningful?(line)
  t = trim(line)
  is_empty(t) == false and starts_with?(t, "#") == false
end

@doc """
machine: A declared machine: its line as written, its URI, host and user, its
key, the store protocol nix speaks to it and the far side's program when the
URI names one (`?remote-program=`), or a refusal naming the line.

    machine("ssh-ng://u@cid?remote-program=/x aarch64-darwin - 1 1 - - -")[:host] #=> "cid"
"""
def machine(line)
  fs = fields(line)
  uri = first(fs)
  if (starts_with?(uri, "ssh://") or starts_with?(uri, "ssh-ng://")) == false
    {line:, ok: false, why: "not an ssh:// or ssh-ng:// URI: #{uri}"}
  else
    target = before_first_or_all(after_first(uri, "://"), "?")
    user = if includes(target, "@")
      before_first(target, "@")
    end
    host = if includes(target, "@")
      after_first(target, "@")
    else
      target
    end
    key = if size(fs) > 2 and fs[2] != "-"
      fs[2]
    end
    {
      line: trim(line),
      ok: true,
      uri:,
      host:,
      user:,
      key:,
      protocol: protocol(uri),
      remote_program: query_param(uri, "remote-program")
    }
  end
end

@doc """
before_first_or_all: The text before the first `sep`, or all of it when there is none.

    before_first_or_all("cid?x=1", "?") #=> "cid"
"""
def before_first_or_all(s, sep)
  if includes(s, sep)
    before_first(s, sep)
  else
    s
  end
end

@doc """
protocol: The store protocol nix speaks to a builder, from its URI's scheme:
`:worker` for ssh-ng:// (the far side runs `nix-daemon --stdio`), `:serve`
for ssh:// (`nix-store --serve --write`).

    protocol("ssh-ng://u@h") #=> :worker
"""
def protocol(uri)
  if starts_with?(uri, "ssh-ng://")
    :worker
  else
    :serve
  end
end

@doc """
query_param: The value of `name` in a URI's query, or nil.

    query_param("ssh-ng://h?a=1&remote-program=/p", "remote-program") #=> "/p"
"""
def query_param(uri, name)
  if includes(uri, "?") == false
    nil
  else
    hit = find_first(
      (kv) -> starts_with?(kv, "#{name}="),
      split(after_first(uri, "?"), "&")
    )
    if hit.nil?
      nil
    else
      after_first(hit, "=")
    end
  end
end

@doc """
entries: Each meaningful line of a declared file, read by `read_line`.

    entries(unlines(["# c", "", "x"]), trim) #=> ["x"]
"""
def entries(text, read_line)
  map(read_line, filter(meaningful?, split(text, line_break)))
end

@doc """
parse: declared remote builders from the machines file.

    size(parse(unlines(["# c", "ssh://root@plo x86_64-linux - 8 8 - - -", "not-a-uri x"]))) #=> 2
"""
def parse(text)
  entries(text, machine)
end

# ── the check ────────────────────────────────────────────────────────

@doc """
remote_command: What nix runs on the far side for this builder: cppnix's
ssh-store (`nix-daemon --stdio`) or legacy-ssh-store (`nix-store --serve
--write`), with the URI's remote program in place of the default.

    remote_command(machine("ssh-ng://h x - 1 1 - - -")) #=> ["nix-daemon", "--stdio"]
"""
def remote_command(m)
  if m[:protocol] == :worker
    [m[:remote_program] or "nix-daemon", "--stdio"]
  else
    [m[:remote_program] or "nix-store", "--serve", "--write"]
  end
end

@doc """
probe_argv: The ssh command that checks one machine: non-interactive, a short
connect timeout, a short keep-alive, and on the far side the very program nix
will run for a build, so "up" means the builder's store answers the protocol
nix speaks, not merely that ssh or `nix --version` does. `ssh` is the binary
to run, by absolute path when the caller has one (services.tehai passes
/usr/bin/ssh on macOS, openssh on NixOS), so the state can name which ssh ran.

    take_n(probe_argv(machine("ssh://root@plo x - 8 8 - - -"), 2, "/usr/bin/ssh"), 3) #=> ["/usr/bin/ssh", "-o", "BatchMode=yes"]
"""
def probe_argv(m, timeout_s, ssh)
  ssh_argv(m, timeout_s, ssh, remote_command(m))
end

@doc """
ssh_argv: The ssh command that runs `remote` on one machine: non-interactive,
with probe_argv's connect timeout and keep-alive, as the machine's user and key.

    last(ssh_argv(machine("ssh://root@plo x - 8 8 - - -"), 2, "ssh", ["uptime"])) #=> "uptime"
"""
def ssh_argv(m, timeout_s, ssh, remote)
  key = if m[:key].nil?
    []
  else
    ["-i", m[:key]]
  end
  dest = if m[:user].nil?
    m[:host]
  else
    "#{m[:user]}@#{m[:host]}"
  end
  concat_lists(
    [
      ssh,
      "-o",
      "BatchMode=yes",
      "-o",
      "ConnectTimeout=#{to_s(timeout_s)}",
      "-o",
      "ServerAliveInterval=#{to_s(timeout_s)}",
      "-o",
      "ServerAliveCountMax=1"
    ],
    concat_lists(key, concat_lists([dest], remote))
  )
end

@doc """
le_bytes: `n` as `k` little-endian bytes, the nix wire format of a u64.

    le_bytes(258, 3) #=> [2, 1, 0]
"""
def le_bytes(n, k)
  if k == 0
    []
  else
    concat_lists([n % 256], le_bytes(floor(n / 256), k - 1))
  end
end

@doc """
handshake: The client's opening magic and the reply's magic for a protocol,
as wire bytes, and the protocol's name (cppnix worker-protocol.hh,
serve-protocol.hh).

    handshake(:worker)[:name] #=> "worker"
"""
def handshake(proto)
  if proto == :worker
    {
      name: "worker",
      hello: le_bytes(1_852_405_859, 8),
      reply: le_bytes(1_685_612_911, 8)
    }
  else
    {
      name: "serve",
      hello: le_bytes(957_128_171, 8),
      reply: le_bytes(1_414_721_227, 8)
    }
  end
end

@doc """
probe: [up?, detail] for one machine. The opening magic of its store protocol
is sent, and it is up only when the far side replies with the protocol's own
magic; the detail is then the protocol version it offers. A failure to start
ssh at all is a down machine with the reason, never an uncaught error for the
whole run.

    probe(probe_target, 2, "") #=> [false, "ssh could not be started: "]
"""
def probe(m, timeout_s, ssh)
  hs = handshake(m[:protocol])
  cap = exec_exchange(
    hs[:hello],
    16,
    timeout_s * 3000,
    *probe_argv(m, timeout_s, ssh)
  ) rescue
    nil
  if cap.nil?
    [false, "ssh could not be started: #{ssh}"]
  else
    out = json_get(cap, :stdout) or []
    if size(out) >= 10 and take_n(out, 8) == hs[:reply]
      [true, "#{hs[:name]} protocol #{to_s(out[9])}.#{to_s(out[8])}"]
    else
      why = last_nonempty_line(stderr_of(cap))
      if is_empty(why)
        [false, "no #{hs[:name]} protocol handshake"]
      else
        [false, why]
      end
    end
  end
end

# ── what gets written ────────────────────────────────────────────────

@doc """
live_text: The live machines file: each live machine's declared line, unchanged.

    live_text([{line: "ssh://root@plo x - 8 8 - - -", up: true}, {line: "ssh://q y", up: false}]) #=> "ssh://root@plo x - 8 8 - - -\n"
"""
def live_text(checked)
  join(
    map((c) -> concat(c[:line], line_break), filter((c) -> c[:up], checked)),
    ""
  )
end

@doc """
states: Each machine's state, carrying `since` forward while up/down is unchanged.

    first(states([{line: "l", host: "h", up: true, detail: "ok"}], [{line: "l", up: true, since_ms: 1000}], 2000))[:since_ms] #=> 1000
"""
def states(checked, previous, now)
  map((c) -> state(c, previous_of(previous, c[:line]), now), checked)
end

@doc """
previous_of: the previous run's state of the machine declared by `line`, or nil when it is new.

    previous_of([{line: "a", up: true, since_ms: 5}], "b") #=> nil
"""
def previous_of(previous, line)
  find_first((p) -> p[:line] == line, previous)
end

@doc """
state: one machine's state for this run: `since` is kept from the previous run while up/down holds, and is now when it flips.

    state({line: "l", host: "h", up: false, detail: "gone"}, {line: "l", up: true, since_ms: 1000}, 3000)[:since_ms] #=> 3000
"""
def state(c, prev, now)
  since = if prev != nil and prev[:up] == c[:up]
    prev[:since_ms]
  else
    now
  end
  {
    line: c[:line],
    host: c[:host],
    up: c[:up],
    since_ms: since,
    checked_ms: now,
    detail: c[:detail],
    busy: c[:busy] == true
  }
end

@doc """
read_previous: A previous state file's machines, or [] when there is none or it is not
JSON: a missing history only resets `since`.

    procedure?(read_previous) #=> true
"""
def read_previous(path)
  text = read_or(path, "")
  if is_empty(text)
    []
  else
    parsed = json_parse(text) rescue nil
    if parsed.nil?
      []
    else
      or_empty(as_json(parsed, "machines"))
    end
  end
end

@doc """
or_empty: A parsed JSON object is a key/value list, not a map, so its fields are read
through deeta (as_json, get_str, get_int), never `get`.

    or_empty(nil) #=> []
"""
def or_empty(xs)
  if xs.nil?
    []
  else
    map(
      fn(p)
        {
          line: get_str(p, "line", ""),
          up: as_json(p, "up") == true,
          since_ms: get_int(p, "since_ms", 0),
          busy: as_json(p, "busy") == true
        }
      end,
      xs
    )
  end
end

@doc """
write_atomic: Write through a temporary beside the target, then rename: atomic on one
filesystem, so a reader sees the old file or the new one.

    procedure?(write_atomic) #=> true
"""
def write_atomic(path, text)
  tmp = "#{path}.tehai-tmp"
  write_file(tmp, text)
  rename_file(tmp, path)
end

# ── one run ──────────────────────────────────────────────────────────

@doc """
bounded: A probe result held to a handshake bound. An up machine slower than
max_ms is down, and the detail names both numbers; a max_ms of 0 keeps the
result as it is.

    bounded([true, "worker protocol 1.38"], 3900, 1500) #=> [false, "slow: handshake 3900 ms > 1500 ms"]
    bounded([true, "worker protocol 1.38"], 200, 1500) #=> [true, "worker protocol 1.38"]
    bounded([true, "worker protocol 1.38"], 3900, 0) #=> [true, "worker protocol 1.38"]
    bounded([false, "no worker protocol handshake"], 3900, 1500) #=> [false, "no worker protocol handshake"]
"""
def bounded(result, elapsed_ms, max_ms)
  if result[0] and max_ms > 0 and elapsed_ms > max_ms
    [false, "slow: handshake #{to_s(elapsed_ms)} ms > #{to_s(max_ms)} ms"]
  else
    result
  end
end

@doc """
timed_probe: probe, held to a handshake bound of max_ms (0 is no bound).

    timed_probe(probe_target, 2, "", 0) #=> [false, "ssh could not be started: "]
"""
def timed_probe(m, timeout_s, ssh, max_ms)
  started = now_ms
  result = probe(m, timeout_s, ssh)
  bounded(result, now_ms - started, max_ms)
end

@doc """
load_command: What the far side runs to report its 1-minute load and its core
count: darwin's sysctl, or linux's /proc/loadavg and nproc when sysctl has no
such keys. One `sh -c` word, so the builder user's login shell only unquotes it.

    first(load_command) #=> "sh"
"""
def load_command()
  [
    "sh",
    "-c",
    "'sysctl -n vm.loadavg hw.ncpu 2>/dev/null || { cat /proc/loadavg; nproc; }'"
  ]
end

@doc """
load_argv: The ssh command that reads one machine's load, on probe_argv's options.

    last(load_argv(machine("ssh://root@plo x - 8 8 - - -"), 2, "ssh")) #=> last(load_command)
"""
def load_argv(m, timeout_s, ssh)
  ssh_argv(m, timeout_s, ssh, load_command)
end

@doc """
number_or_nil: A Float from numeric text, or nil for anything else, NaN included.

    number_or_nil("1/234") #=> nil
"""
def number_or_nil(text)
  n = to_float(text) rescue nil
  if n.nil? or n != n
    nil
  else
    n
  end
end

@doc """
parse_load: {load:, cores:} from load_command's output, or nil when it does
not read. Darwin prints `{ 1m 5m 15m }` then the core count; linux prints
/proc/loadavg then nproc. The first line's first number is the 1-minute load,
the last line is the core count.

    parse_load(unlines(["{ 18.90 17.10 16.42 }", "10"])) #=> {load: 18.9, cores: 10}
    parse_load(unlines(["0.52 0.58 0.59 1/234 5678", "8"])) #=> {load: 0.52, cores: 8}
    parse_load("Permission denied") #=> nil
"""
def parse_load(text)
  ls = filter((l) -> is_empty(l) == false, map(trim, split(text, line_break)))
  if size(ls) < 2
    nil
  else
    toks = fields(replace(replace(first(ls), "{", " "), "}", " "))
    load = number_or_nil(first(toks))
    cores = to_int(last(ls))
    if load.nil? or cores.nil? or load < 0 or cores < 1
      nil
    else
      {load:, cores:}
    end
  end
end

@doc """
per_core: A load per core, to one decimal place, as the state's detail writes it.

    per_core({load: 190, cores: 10}) #=> "19.0"
"""
def per_core(l)
  to_s(round(l[:load] / l[:cores] * 10) / 10.0)
end

@doc """
busy?: Whether a machine at `ratio` load per core is too busy to take work. A
machine that was not busy turns busy above `max`; a busy one stays busy until
it is below `resume` and not above `max`, so a load near the line does not
flap it in and out. A `max` of 0 turns the check off.

    busy?(2.1, false, 2.0, 1.5) #=> true
    busy?(1.8, true, 2.0, 1.5) #=> true
    busy?(1.8, false, 2.0, 1.5) #=> false
    busy?(1.4, true, 2.0, 1.5) #=> false
    busy?(50, false, 0, 1.5) #=> false
"""
def busy?(ratio, was_busy, max, resume)
  if max <= 0
    false
  elsif was_busy
    ratio >= resume or ratio > max
  else
    ratio > max
  end
end

@doc """
loaded: A probe result held to a load bound. An up machine whose load per core
busy? judges too high is busy: down, with `busy: true` and the load named. A
machine that answered the handshake but whose load read then `:stalled` (timed
out, or ssh itself failed) is busy too: it cannot run a trivial command in
time, so it cannot build. Output that came back but did not parse (nil) keeps
the handshake's verdict, unless the machine was busy: it returns only on a load
that reads below the resume bound. A `max` of 0 turns every load check off.

    loaded([true, "worker protocol 1.38"], {load: 189, cores: 10}, false, 2.0, 1.5) #=> [false, "busy: load 18.9/core", true]
    loaded([true, "worker protocol 1.38"], {load: 4, cores: 10}, false, 2.0, 1.5) #=> [true, "worker protocol 1.38, load 0.4/core"]
    loaded([true, "worker protocol 1.38"], nil, false, 2.0, 1.5) #=> [true, "worker protocol 1.38"]
    loaded([true, "worker protocol 1.38"], :stalled, false, 2.0, 1.5) #=> [false, "busy: load read timed out after handshake", true]
"""
def loaded(result, l, was_busy, max, resume)
  if result[0] == false or max <= 0
    result
  elsif l == :stalled
    [false, "busy: load read timed out after handshake", true]
  elsif l.nil? and was_busy
    [false, "busy: load unread since busy", true]
  elsif l.nil?
    result
  elsif busy?(l[:load] / l[:cores], was_busy, max, resume)
    [false, "busy: load #{per_core(l)}/core", true]
  else
    [true, "#{result[1]}, load #{per_core(l)}/core"]
  end
end

@doc """
read_load: One machine's load over ssh, bounded like the probe: the load,
`:stalled` when the read timed out or ssh itself failed (exit 255), or nil when
ssh cannot start here or prints what parse_load cannot read.

    read_load(probe_target, 1, "/nonexistent/ssh") #=> nil
"""
def read_load(m, timeout_s, ssh)
  cap = exec_within(timeout_s * 3000, *load_argv(m, timeout_s, ssh)) rescue nil
  if cap.nil?
    nil
  else
    stalled_or_parsed(
      json_get(cap, :timed_out) == true,
      status_of(cap),
      stdout_of(cap)
    )
  end
end

@doc """
stalled_or_parsed: A load read's verdict from its capture: `:stalled` when it
timed out or ssh exited 255 (its own failure), else parse_load of its output.

    stalled_or_parsed(true, -1, "") #=> :stalled
    stalled_or_parsed(false, 255, "") #=> :stalled
    stalled_or_parsed(false, 1, "restricted") #=> nil
"""
def stalled_or_parsed(timed_out, status, out)
  if timed_out or status == 255
    :stalled
  else
    parse_load(out)
  end
end

@doc """
local_names: The names that mean this machine: the loopback names and the
host's own name, short and long.

    local_names("ryn.bravo.pleme.internal") #=> ["localhost", "127.0.0.1", "::1", "ryn.bravo.pleme.internal", "ryn"]
"""
def local_names(hostname)
  base = %w[localhost 127.0.0.1 ::1]
  if is_empty(hostname)
    base
  else
    concat_lists(base, [hostname, before_first_or_all(hostname, ".")])
  end
end

@doc """
local?: Whether a declared machine is this one, which tehai never marks busy.

    local?({host: "ryn"}, local_names("ryn.bravo.pleme.internal")) #=> true
"""
def local?(m, names)
  contains(names, m[:host]) or
    contains(names, before_first_or_all(m[:host], "."))
end

@doc """
was_busy?: Whether the previous run left the machine declared by `line` busy.

    was_busy?([{line: "a", busy: true}], "a") #=> true
"""
def was_busy?(previous, line)
  p = previous_of(previous, line)
  p != nil and p[:busy] == true
end

@doc """
judged: A probe result with the machine's load read and judged by loaded, when
`load` names the bounds ({max:, resume:, local:}). An unset `load`, a down
machine and this machine itself keep the result as it is.

    judged(probe_target, [false, "down"], [], 1, "ssh", {max: 2.0, resume: 1.5, local: []}) #=> [false, "down"]
"""
def judged(m, result, previous, timeout_s, ssh, load)
  if load.nil? or result[0] == false or local?(m, load[:local])
    result
  else
    loaded(
      result,
      read_load(m, timeout_s, ssh),
      was_busy?(previous, m[:line]),
      load[:max],
      load[:resume]
    )
  end
end

@doc """
run: Check every declared machine once; write the live file and the state.
An up machine whose handshake takes longer than max_ms is written down; 0 is
no bound. With `load` ({max:, resume:, local:}) an up machine is also judged
by its load per core, and a busy one is left out. The state record is what it
answers.

    procedure?(run) #=> true
"""
def run(declared_path, live_path, state_path, timeout_s, ssh, max_ms, load?)
  now = now_ms
  previous = read_previous(state_path)
  machines = parse(read_or(declared_path, ""))
  good = filter((m) -> m[:ok], machines)
  refused = map(
    (m) -> {line: m[:line], why: m[:why]},
    filter((m) -> m[:ok] == false, machines)
  )
  checked = map(
    fn(m)
      kakehashi::tehai::checked(
        m,
        judged(
          m,
          timed_probe(m, timeout_s, ssh, max_ms),
          previous,
          timeout_s,
          ssh,
          load
        )
      )
    end,
    good
  )
  states = kakehashi::tehai::states(checked, previous, now)
  mkdir_p(path_dirname(live_path))
  write_atomic(live_path, live_text(checked))
  record = {
    checked_ms: now,
    declared: declared_path,
    live: live_path,
    ssh:,
    machines: states,
    refused:
  }
  mkdir_p(path_dirname(state_path))
  write_atomic(state_path, json_stringify(record))
  record
end

@doc """
checked: one declared entry paired with its probe result, the row live_text and states read.

    checked({line: "l", host: "h"}, [true, "ok"]) #=> {line: "l", host: "h", up: true, detail: "ok", busy: false}
"""
def checked(m, result)
  {
    line: m[:line],
    host: m[:host],
    up: result[0],
    detail: result[1],
    busy: size(result) > 2 and result[2] == true
  }
end

# ── substituters ─────────────────────────────────────────────────────
# A peer binary cache that is down costs every narinfo lookup a connect
# timeout plus retries, the same way a dead builder costs every dispatch.
# The declared list is one URL per line; the live ones are written as an
# `extra-substituters` line in a file nix.conf includes with `!include`.

@doc """
substituter: A declared substituter: its URL as written (a `?priority=` query
kept, since nix reads it), its host, how it is probed (an http one by the
base its `nix-cache-info` is read under, an ssh-ng one as the machine whose
store must answer the worker handshake) and the locality it must meet, read
from the `key=value` fields after the URL (requirement); or a refusal naming
the line.

    get(substituter("http://cid:5001?priority=29 locality=any"), :base) #=> "http://cid:5001"
    get(substituter("http://cid:5001"), :ok) #=> false
"""
def substituter(line, default_locality?)
  fs = fields(line)
  base = substituter_url(first(fs))
  req = requirement(rest(fs), default_locality)
  if base[:ok] == false
    base
  elsif req[:ok] == false
    {line: base[:line], ok: false, why: req[:why]}
  elsif req[:locality] == :lan and base[:transport] == :ssh
    {
      line: base[:line],
      ok: false,
      why: "locality=lan is measured over http; an ssh-ng substituter declares locality=any"
    }
  else
    {
      line: base[:line],
      ok: true,
      host: base[:host],
      base: base[:base],
      transport: base[:transport],
      machine: base[:machine],
      locality: req[:locality],
      lan: req[:lan],
      max_rtt_ms: req[:max_rtt_ms],
      max_fetch_ms: req[:max_fetch_ms]
    }
  end
end

@doc """
substituter_url: A declared substituter's URL alone: its host and how it is
probed, or a refusal naming it.

    substituter_url("http://rio:5000")[:transport] #=> :http
"""
def substituter_url(url)
  if starts_with?(url, "ssh-ng://")
    m = ssh_substituter_machine(url)
    {line: url, ok: true, host: m[:host], transport: :ssh, machine: m}
  elsif (starts_with?(url, "http://") or starts_with?(url, "https://")) == false
    {
      line: url,
      ok: false,
      why: "not an http://, https:// or ssh-ng:// URL: #{url}"
    }
  else
    base = before_first(url, "?")
    host = before_first(after_first(base, "://"), "/")
    {line: url, ok: true, host:, base:, transport: :http}
  end
end

@doc """
ssh_substituter_machine: The machine an ssh-ng substituter is probed as: its
user and host, its `?ssh-key=` as the key and its `?remote-program=` as the
far side's program, the same fields a machines-file line gives a builder.

    ssh_substituter_machine("ssh-ng://root@cid?ssh-key=/k&priority=30")[:key] #=> "/k"
"""
def ssh_substituter_machine(url)
  key = query_param(url, "ssh-key")
  machine("#{url} - #{key or "-"}")
end

@doc """
parse_substituters: declared substituters, one URL per line.

    length(parse_substituters(unlines(["# peers", "http://rio:5000"]))) #=> 1
"""
def parse_substituters(text, default_locality?)
  entries(text, (l) -> substituter(l, default_locality))
end

@doc """
cache_info_argv: The curl command that reads one substituter's
`nix-cache-info`: silent, failing on an HTTP error, with a short connect
timeout and a whole-request bound, so "up" means the cache answers as a nix
cache, not merely that the port is open.

    last(cache_info_argv(substituter("http://rio:5000 locality=any"), 2, "curl")) #=> "http://rio:5000/nix-cache-info"
"""
def cache_info_argv(s, timeout_s, curl)
  [
    curl,
    "-fsS",
    "--connect-timeout",
    to_s(timeout_s),
    "--max-time",
    to_s(timeout_s * 2),
    "#{s[:base]}/nix-cache-info"
  ]
end

@doc """
probe_substituter: [up?, detail] for one substituter: an ssh-ng one by the
builder probe over `ssh`, a `locality=lan` http one by probe_lan under
`link` (default_link when unset), any other http one by its `nix-cache-info`
over `curl`. A program that cannot start is a down substituter with the
reason, never an uncaught error for the run.

    probe_substituter(cache_target, 1, "", "ssh") #=> [false, "curl could not be started: "]
"""
def probe_substituter(s, timeout_s, curl, ssh, link?)
  if s[:transport] == :ssh
    probe(s[:machine], timeout_s, ssh)
  elsif s[:locality] == :lan
    probe_lan(s, timeout_s, curl, link or default_link)
  else
    probe_cache_info(s, timeout_s, curl)
  end
end

@doc """
probe_cache_info: [up?, detail] for an http substituter: up only when its
`nix-cache-info` answers as a nix cache.

    probe_cache_info(cache_target, 1, "") #=> [false, "curl could not be started: "]
"""
def probe_cache_info(s, timeout_s, curl)
  cap = exec_capture(*cache_info_argv(s, timeout_s, curl)) rescue nil
  if cap.nil?
    [false, "curl could not be started: #{curl}"]
  elsif status_of(cap) == 0 and includes(stdout_of(cap), "StoreDir:")
    [true, trim(first(split(stdout_of(cap), line_break)))]
  else
    [false, last_nonempty_line(stderr_of(cap))]
  end
end

# ── locality ─────────────────────────────────────────────────────────
# A substituter that answers but slowly costs every narinfo lookup its round
# trip, so up is not enough. A `locality=lan` substituter is live only when
# the address curl reached is routed through an interface that is not a
# tunnel, sits inside a declared LAN prefix, and answers inside the declared
# round-trip and narinfo bounds. `locality=any` is the up/down check alone.

@doc """
requirement: The locality a substituter line declares after its URL, as
`key=value` fields: `locality` (lan, the default, or any), `lan` (IPv4
prefixes, comma separated), `max_rtt_ms` and `max_fetch_ms` (whole
milliseconds; unset takes the run's bound). A lan locality with no prefix,
an unknown key or a bad value is a refusal naming it.

    requirement(["locality=any"])[:locality] #=> :any
    requirement(["lan=192.168.1.0/24"])[:lan] #=> ["192.168.1.0/24"]
    requirement([])[:ok] #=> false
    requirement([], :any)[:locality] #=> :any
    requirement(["locality=near"])[:why] #=> "locality is lan or any, not near"
"""
def requirement(kvs, default_locality?)
  r = requirement_fields(
    kvs,
    {
      ok: true,
      locality: default_locality or :lan,
      lan: [],
      max_rtt_ms: nil,
      max_fetch_ms: nil
    }
  )
  if r[:ok] and r[:locality] == :lan and is_empty(r[:lan])
    {
      ok: false,
      why: "locality=lan needs lan=<prefix>: no LAN prefix is declared"
    }
  else
    r
  end
end

@doc """
requirement_fields: `acc` with each `key=value` field read into it, in order, stopping at the first refusal.

    requirement_fields(["max_rtt_ms=3"], {ok: true})[:max_rtt_ms] #=> 3
"""
def requirement_fields(kvs, acc)
  if is_empty(kvs) or acc[:ok] == false
    acc
  else
    requirement_fields(rest(kvs), requirement_field(first(kvs), acc))
  end
end

@doc """
requirement_field: `acc` with one `key=value` field read into it, or a refusal naming the field.

    requirement_field("max_fetch_ms=-1", {ok: true})[:ok] #=> false
"""
def requirement_field(kv, acc)
  key = before_first_or_all(kv, "=")
  value = if includes(kv, "=")
    after_first(kv, "=")
  else
    ""
  end
  if key == "locality"
    if value == "lan"
      assoc(acc, :locality, :lan)
    elsif value == "any"
      assoc(acc, :locality, :any)
    else
      {ok: false, why: "locality is lan or any, not #{value}"}
    end
  elsif key == "lan"
    prefixes = filter((p) -> is_empty(p) == false, split(value, ","))
    bad = find_first((p) -> parse_prefix(p).nil?, prefixes)
    if is_empty(prefixes)
      {ok: false, why: "lan= names no prefix"}
    elsif bad != nil
      {ok: false, why: "not an IPv4 prefix: #{bad}"}
    else
      assoc(acc, :lan, prefixes)
    end
  elsif key == "max_rtt_ms" or key == "max_fetch_ms"
    n = to_int(value)
    if n.nil? or n < 0
      {ok: false, why: "#{key} is a whole number of milliseconds, not #{value}"}
    elsif key == "max_rtt_ms"
      assoc(acc, :max_rtt_ms, n)
    else
      assoc(acc, :max_fetch_ms, n)
    end
  else
    {ok: false, why: "unknown field #{kv}"}
  end
end

@doc """
ipv4: An IPv4 address as one integer, or nil for anything else.

    ipv4("192.168.1.3") #=> 3232235779
    ipv4("100.91.10") #=> nil
    ipv4("fe80::1") #=> nil
"""
def ipv4(text)
  ps = split(text, ".")
  ns = map(to_int, ps)
  if size(ps) != 4 or any?((n) -> n.nil? or n < 0 or n > 255, ns)
    nil
  else
    ((ns[0] * 256 + ns[1]) * 256 + ns[2]) * 256 + ns[3]
  end
end

@doc """
parse_prefix: An IPv4 prefix `a.b.c.d/n` as {net:, bits:}, or nil.

    parse_prefix("192.168.1.0/24") #=> {net: 3232235776, bits: 24}
    parse_prefix("192.168.1.0/33") #=> nil
    parse_prefix("192.168.1.0") #=> nil
"""
def parse_prefix(text)
  net = ipv4(before_first_or_all(text, "/"))
  bits = if includes(text, "/")
    to_int(after_first(text, "/"))
  end
  if net.nil? or bits.nil? or bits < 0 or bits > 32
    nil
  else
    {net:, bits:}
  end
end

@doc """
pow2: 2 to the power k, for k from 0.

    pow2(8) #=> 256
"""
def pow2(k)
  if k <= 0
    1
  else
    2 * pow2(k - 1)
  end
end

@doc """
on_lan?: Whether an address falls inside any of the declared prefixes.

    on_lan?("192.168.1.3", ["10.0.0.0/8", "192.168.1.0/24"]) #=> true
    on_lan?("10.8.0.7", ["192.168.1.0/24"]) #=> false
    on_lan?("", ["192.168.1.0/24"]) #=> false
"""
def on_lan?(address, prefixes)
  ip = ipv4(address)
  ip != nil and
    any?(
      fn(text)
        p = parse_prefix(text)
        span = pow2(32 - p[:bits])
        floor(ip / span) == floor(p[:net] / span)
      end,
      prefixes
    )
end

@doc """
route_argv: The command that names the interface an address is routed
through: iproute2's `ip route get` when `route` is `ip`, else the BSD
`route -n get` macOS ships.

    route_argv("/sbin/route", "192.168.1.3") #=> ["/sbin/route", "-n", "get", "192.168.1.3"]
    route_argv("/bin/ip", "192.168.1.3") #=> ["/bin/ip", "route", "get", "192.168.1.3"]
"""
def route_argv(route, address)
  if path_basename(route) == "ip"
    [route, "route", "get", address]
  else
    [route, "-n", "get", address]
  end
end

@doc """
route_interface: The interface a route lookup names: macOS's `interface:`
line, or the word after `dev` in iproute2's answer; nil when neither is there.

    route_interface(unlines(["   route to: 192.168.1.3", "  interface: en0"])) #=> "en0"
    route_interface("192.168.1.3 dev wlan0 src 192.168.1.9 uid 0") #=> "wlan0"
    route_interface("route: writing to routing socket: not in table") #=> nil
"""
def route_interface(text)
  ls = map(trim, split(text, line_break))
  hit = find_first((l) -> starts_with?(l, "interface:"), ls)
  if hit != nil
    trim(after_first(hit, ":"))
  else
    after_dev(fields(join(ls, " ")))
  end
end

@doc """
after_dev: The word after the first `dev`, or nil.

    after_dev(["a", "dev", "eth0"]) #=> "eth0"
"""
def after_dev(toks)
  if size(toks) < 2
    nil
  elsif first(toks) == "dev"
    toks[1]
  else
    after_dev(rest(toks))
  end
end

@doc """
interface_of: The interface this machine routes `address` through, read by
running `route`; nil when it cannot run or names none.

    interface_of("/nonexistent/route", "192.168.1.3") #=> nil
"""
def interface_of(route, address)
  cap = exec_capture(*route_argv(route, address)) rescue nil
  if cap.nil?
    nil
  else
    route_interface(stdout_of(cap))
  end
end

@doc """
tunnel?: Whether an interface is a tunnel by its name: one that starts with
any of the declared tunnel prefixes (utun, tailscale, ppp, wg …).

    tunnel?("utun5", ["utun", "tailscale"]) #=> true
    tunnel?("en0", ["utun", "tailscale"]) #=> false
"""
def tunnel?(iface, tunnels)
  any?((p) -> starts_with?(iface, p), tunnels)
end

@doc """
metered_argv: The curl command that fetches `url` and appends, on a last
line, its HTTP code, the address it reached and its name-lookup, connect and
total times in seconds.

    last(metered_argv("http://plo:5000/nix-cache-info", 2, "curl")) #=> "http://plo:5000/nix-cache-info"
"""
def metered_argv(url, timeout_s, curl)
  [
    curl,
    "-sS",
    "--connect-timeout",
    to_s(timeout_s),
    "--max-time",
    to_s(timeout_s * 2),
    "-w",
    join_lines(
      [
        "",
        "%{http_code} %{remote_ip} %{time_namelookup} %{time_connect} %{time_total}"
      ]
    ),
    url
  ]
end

@doc """
read_metered: One metered fetch from its output: {code:, ip:, rtt_ms:,
fetch_ms:, body:}. The round trip is the TCP connect less the name lookup;
the fetch is the whole request less the name lookup. nil when the last line
does not carry all five numbers (curl never reached an address).

    read_metered(unlines(["StoreDir: /nix/store", "200 192.168.1.3 0.002 0.005 0.009"]))[:rtt_ms] #=> 3.0
    read_metered("000  0.000 0.000 1.001") #=> nil
"""
def read_metered(out)
  ls = split(trim(out), line_break)
  ms = fields(last(ls))
  if size(ms) < 5
    nil
  else
    lookup = number_or_nil(ms[2])
    connect = number_or_nil(ms[3])
    total = number_or_nil(ms[4])
    if lookup.nil? or connect.nil? or total.nil?
      nil
    else
      {
        code: ms[0],
        ip: ms[1],
        rtt_ms: tenth((connect - lookup) * 1000),
        fetch_ms: tenth((total - lookup) * 1000),
        body: join(take_n(ls, size(ls) - 1), line_break)
      }
    end
  end
end

@doc """
tenth: A number of milliseconds to one decimal place.

    tenth(2.9999) #=> 3.0
"""
def tenth(x)
  round(x * 10) / 10.0
end

@doc """
metered: One metered fetch of `url`: read_metered of curl's output, with
`err` the last line curl wrote to stderr; nil when curl cannot start.

    metered("http://plo:5000/nix-cache-info", 1, "/nonexistent/curl") #=> nil
"""
def metered(url, timeout_s, curl)
  cap = exec_capture(*metered_argv(url, timeout_s, curl)) rescue nil
  if cap.nil?
    nil
  else
    m = read_metered(stdout_of(cap))
    err = last_nonempty_line(stderr_of(cap))
    if m.nil?
      {code: "000", ip: "", rtt_ms: 0, fetch_ms: 0, body: "", err:}
    else
      assoc(m, :err, err)
    end
  end
end

@doc """
answered: The reason a metered fetch failed: curl's own error when it
wrote one, else the HTTP code.

    answered({code: "403", err: ""}) #=> "HTTP 403"
"""
def answered(m)
  if is_empty(m[:err])
    "HTTP #{m[:code]}"
  else
    m[:err]
  end
end

@doc """
probe_lan: [up?, detail] for a `locality=lan` http substituter. Its
`nix-cache-info` must answer as a nix cache; the address curl reached must be
routed through a non-tunnel interface and sit inside one of its LAN
prefixes; the round trip (the lower of two TCP connects) must be at most
max_rtt_ms and one narinfo request (a hit or a miss) at most max_fetch_ms.
The detail names the interface, the address and both times, or the one
reason it is out.

    probe_lan(lan_target, 1, "/nonexistent/curl", default_link) #=> [false, "curl could not be started: /nonexistent/curl"]
"""
def probe_lan(s, timeout_s, curl, link)
  info = metered("#{s[:base]}/nix-cache-info", timeout_s, curl)
  if info.nil?
    [false, "curl could not be started: #{curl}"]
  elsif info[:code] != "200" or includes(info[:body], "StoreDir:") == false
    [false, answered(info)]
  else
    iface = interface_of(link[:route], info[:ip])
    out = route_verdict(s, info[:ip], iface, link)
    if out != nil
      out
    else
      timing_verdict(
        s,
        info,
        metered("#{s[:base]}/#{link[:narinfo]}.narinfo", timeout_s, curl),
        iface,
        link
      )
    end
  end
end

@doc """
route_verdict: Why an address is not on the LAN, or nil when it is: no
route read, a tunnel interface, or an address outside every LAN prefix.

    route_verdict(lan_target, "10.8.0.7", "utun5", default_link) #=> [false, "tunnel: 10.8.0.7 via utun5"]
    route_verdict(lan_target, "10.1.2.3", "en0", default_link) #=> [false, "off LAN: 10.1.2.3 via en0 is in none of 192.168.1.0/24"]
    route_verdict(lan_target, "192.168.1.3", "en0", default_link) #=> nil
"""
def route_verdict(s, ip, iface, link)
  if iface.nil?
    [false, "no route read for #{ip}"]
  elsif tunnel?(iface, link[:tunnels])
    [false, "tunnel: #{ip} via #{iface}"]
  elsif on_lan?(ip, s[:lan]) == false
    [false, "off LAN: #{ip} via #{iface} is in none of #{join(s[:lan], ",")}"]
  end
end

@doc """
timing_verdict: The verdict for a substituter on the LAN: the narinfo
request must answer (a hit or a miss), the round trip (the lower of the two
TCP connects) must be at most its max_rtt_ms and the narinfo request at most
its max_fetch_ms; the entry's own bound wins over the run's.

    timing_verdict(lan_target, {rtt_ms: 9.0}, {code: "404", rtt_ms: 8.0, fetch_ms: 12.0}, "en0", default_link) #=> [false, "slow: rtt 8.0 ms > 5 ms via en0"]
    timing_verdict(lan_target, {rtt_ms: 3.0}, {code: "404", rtt_ms: 2.5, fetch_ms: 6.1}, "en0", default_link) #=> [true, "lan: via en0, rtt 2.5 ms, narinfo 6.1 ms"]
"""
def timing_verdict(s, info, nar, iface, link)
  max_rtt = s[:max_rtt_ms] or link[:max_rtt_ms]
  max_fetch = s[:max_fetch_ms] or link[:max_fetch_ms]
  if nar.nil?
    [false, "narinfo did not answer: curl could not be started"]
  elsif nar[:code] != "200" and nar[:code] != "404"
    [false, "narinfo did not answer: #{answered(nar)}"]
  else
    rtt = if info[:rtt_ms] < nar[:rtt_ms]
      info[:rtt_ms]
    else
      nar[:rtt_ms]
    end
    if rtt > max_rtt
      [false, "slow: rtt #{to_s(rtt)} ms > #{to_s(max_rtt)} ms via #{iface}"]
    elsif nar[:fetch_ms] > max_fetch
      [
        false,
        "slow: narinfo #{to_s(nar[:fetch_ms])} ms > #{to_s(max_fetch)} ms via #{iface}"
      ]
    else
      [
        true,
        "lan: via #{iface}, rtt #{to_s(rtt)} ms, narinfo #{to_s(nar[:fetch_ms])} ms"
      ]
    end
  end
end

@doc """
link_of: The locality and reload settings of a run, from tehai's settled
config: the route and ps programs, the tunnel prefixes, the default bounds,
the narinfo the throughput probe asks for, and the command that makes the nix
daemon read nix.conf again (nil: never).

    link_of(settei::defaults_of(config_model))[:max_rtt_ms] #=> 5
"""
def link_of(c)
  default_locality = if c["default_locality"] == "any"
    :any
  else
    :lan
  end
  reload = if is_empty(c["reload"])
    nil
  else
    fields(c["reload"])
  end
  {
    route: c["route"],
    ps: c["ps"],
    daemon: c["daemon"],
    tunnels: filter(
      (t) -> is_empty(t) == false,
      split(c["tunnel_interfaces"], ",")
    ),
    max_rtt_ms: c["max_rtt_ms"],
    max_fetch_ms: c["max_fetch_ms"],
    narinfo: c["probe_narinfo"],
    default_locality:,
    reload:
  }
end

@doc """
default_link: link_of tehai's defaults.

    default_link[:reload] #=> nil
"""
def default_link()
  link_of(settei::defaults_of(config_model))
end

# ── the daemon reads nix.conf at start only ─────────────────────────
# nix-daemon reads nix.conf, and the fragment it includes, when it starts; a
# client does not forward the settings it read from a file (measured
# 2026-12-22 on ryn, nix 2.31.5: the fragment through NIX_CONF_DIR changed
# nothing, the same line through NIX_CONFIG did). So a changed live set
# reaches substitution only through a daemon restart, and tehai makes one
# only while the daemon serves no client.

@doc """
etime_ms: ps's elapsed time `[[dd-]hh:]mm:ss` in milliseconds, or nil.

    etime_ms("01-01:19:39") #=> 91179000
    etime_ms("11:45") #=> 705000
    etime_ms("x") #=> nil
"""
def etime_ms(text)
  days = if includes(text, "-")
    to_int(before_first(text, "-"))
  else
    0
  end
  clock = map(to_int, split(before_first_or_all_rev(text), ":"))
  if days.nil? or
      any?((n) -> n.nil?, clock) or
      size(clock) < 2 or
      size(clock) > 3
    nil
  else
    (days * 86400 + clock_s(clock, 0)) * 1000
  end
end

@doc """
clock_s: Seconds in a `hh:mm:ss` or `mm:ss` clock, read left to right.

    clock_s([1, 19, 39], 0) #=> 4779
"""
def clock_s(xs, acc)
  if is_empty(xs)
    acc
  else
    clock_s(rest(xs), acc * 60 + first(xs))
  end
end

@doc """
before_first_or_all_rev: The clock part of an etime, after any `dd-`.

    before_first_or_all_rev("01-01:19:39") #=> "01:19:39"
"""
def before_first_or_all_rev(text)
  if includes(text, "-")
    after_first(text, "-")
  else
    text
  end
end

@doc """
daemon_of: The daemon named `name` in `ps -axo pid=,ppid=,etime=,comm=`
output: {age_ms:, workers:}, its age and how many of its forked workers (a
client each) run now; nil when no process has that name. A restart leaves the
workers of the old daemon behind with no daemon parent, and each is older than
the daemon that replaced theirs, so the daemon is the youngest of those with
none, and init's child where one is.

    daemon_of(unlines(["39880 1 27-08:36:17 /nix/store/x/bin/nix-daemon", "7055 39880 01:17:31 /nix/store/x/bin/nix-daemon", "9 1 00:01 /bin/zsh"]), "nix-daemon")[:workers] #=> 1
    daemon_of(unlines(["95069 1 25:00 /x/nix-daemon", "62355 1 00:30 /x/nix-daemon"]), "nix-daemon")[:age_ms] #=> 30000
"""
def daemon_of(text, name)
  procs = filter(
    (p) -> p != nil,
    map(
      fn(l)
        fs = fields(l)
        if size(fs) < 4 or path_basename(last(fs)) != name
          nil
        else
          {pid: fs[0], ppid: fs[1], age_ms: etime_ms(fs[2])}
        end
      end,
      split(text, line_break)
    )
  )
  pids = map((p) -> p[:pid], procs)
  tops = filter(
    (p) -> contains(pids, p[:ppid]) == false and p[:age_ms] != nil,
    procs
  )
  held = filter((p) -> p[:ppid] == "1", tops)
  running = if is_empty(held)
    tops
  else
    held
  end
  parent = find_first(
    (p) -> any?((q) -> q[:age_ms] < p[:age_ms], running) == false,
    running
  )
  if parent.nil?
    nil
  else
    {
      age_ms: parent[:age_ms],
      workers: size(filter((p) -> p[:ppid] == parent[:pid], procs))
    }
  end
end

@doc """
reload_action: What a run does about the daemon: `:current` when it started
after the live file last changed (with 2 s for ps's whole seconds),
`:reload` when it is older and serves no client, `:pending` when it is older
and busy, so a build is never cut.

    reload_action(1000, 5000, 3) #=> :current
    reload_action(9000, 5000, 0) #=> :reload
    reload_action(9000, 5000, 2) #=> :pending
"""
def reload_action(live_mtime_ms, started_ms, workers)
  if live_mtime_ms <= started_ms + 2000
    :current
  elsif workers == 0
    :reload
  else
    :pending
  end
end

@doc """
reload_daemon: Bring the nix daemon onto the live file when it is behind:
read its age and workers with `ps`, then restart it with the reload command
only when it is idle. The record says what was done and why.

    reload_daemon("/nonexistent", default_link, 0)[:action] #=> "off"
"""
def reload_daemon(live_path, link, now)
  if link[:reload].nil?
    {action: "off"}
  else
    cap = exec_capture(link[:ps], "-axo", "pid=,ppid=,etime=,comm=") rescue nil
    d = if cap.nil?
      nil
    else
      daemon_of(stdout_of(cap), link[:daemon])
    end
    mtime = file_mtime_ms(live_path) rescue nil
    if d.nil?
      {action: "unseen", detail: "no #{link[:daemon]} in #{link[:ps]}"}
    elsif mtime.nil?
      {action: "current", detail: "no live file"}
    else
      a = reload_action(mtime, now - d[:age_ms], d[:workers])
      if a == :reload
        r = exec_within(30000, *link[:reload]) rescue nil
        why = if r.nil?
          "could not start #{first(link[:reload])}"
        else
          "exit #{to_s(status_of(r))}"
        end
        {action: "reloaded", detail: why}
      elsif a == :pending
        {
          action: "pending",
          detail: "#{to_s(d[:workers])} client(s) connected; retried next run"
        }
      else
        {action: "current"}
      end
    end
  end
end

@doc """
write_changed: Write `text` to `path` (atomically) only when it differs from
what is there, so the file's mtime marks the last change; whether it wrote.

    procedure?(write_changed) #=> true
"""
def write_changed(path, text)
  if path_exists(path) and read_or(path, "") == text
    false
  else
    write_atomic(path, text)
    true
  end
end

@doc """
substituters_text: The nix.conf fragment for the live substituters: one
`extra-substituters` line, or nothing when none answers.

    substituters_text([]) #=> ""
"""
def substituters_text(checked)
  live = map((c) -> c[:line], filter((c) -> c[:up], checked))
  if is_empty(live)
    ""
  else
    "extra-substituters = #{join(live, " ")}#{line_break}"
  end
end

@doc """
run_substituters: Check every declared substituter once; write the live
fragment when it changed, bring the nix daemon onto it when `link` names a
reload command (reload_daemon), and write the state. The state record is
what it answers.

    procedure?(run_substituters) #=> true
"""
def run_substituters(
  declared_path,
  live_path,
  state_path,
  timeout_s,
  curl,
  ssh,
  link?
)
  l = link or default_link
  now = now_ms
  declared = parse_substituters(
    read_or(declared_path, ""),
    l[:default_locality]
  )
  good = filter((s) -> s[:ok], declared)
  refused = map(
    (s) -> {line: s[:line], why: s[:why]},
    filter((s) -> s[:ok] == false, declared)
  )
  checked = map(
    fn(s)
      kakehashi::tehai::checked(
        s,
        probe_substituter(s, timeout_s, curl, ssh, l)
      )
    end,
    good
  )
  states = kakehashi::tehai::states(checked, read_previous(state_path), now)
  mkdir_p(path_dirname(live_path))
  changed = write_changed(live_path, substituters_text(checked))
  record = {
    checked_ms: now,
    declared: declared_path,
    live: live_path,
    curl:,
    ssh:,
    machines: states,
    refused:,
    changed:,
    reload: reload_daemon(live_path, l, now)
  }
  mkdir_p(path_dirname(state_path))
  write_atomic(state_path, json_stringify(record))
  record
end

@doc """
config_model: tehai's core model: the files it reads and writes, how long a probe may take, and the programs it runs. Each key's environment name is the one the daemon has always read (TEHAI_TIMEOUT_S for timeout_s).

    settei::defaults_of(config_model)["timeout_s"] #=> 2
"""
def config_model()
  k = settei::knob
  {
    "declared" => k(
      "/etc/nix/machines",
      {doc: "the machines file nix-darwin or NixOS declares"}
    ),
    "live" => k(
      "/var/run/tehai/machines",
      {doc: "the machines file of the builders that answered"}
    ),
    "state" => k(
      "/var/run/tehai/state.json",
      {doc: "the state record of the last check"}
    ),
    "timeout_s" => k(
      2,
      {min: 1, unit: "seconds", doc: "how long one probe may take"}
    ),
    "ssh" => k(
      "ssh",
      {
        doc: "the ssh binary; a bare name is looked up on PATH, and the state says so"
      }
    ),
    "max_handshake_ms" => k(
      0,
      {
        min: 0,
        unit: "milliseconds",
        doc: "a builder slower to answer is left out; 0 keeps every builder that answers"
      }
    ),
    "max_load_per_core" => k(
      2.0,
      {
        min: 0,
        doc: "a builder whose 1-minute load per core rises above this is busy and left out; 0 keeps every builder whatever its load"
      }
    ),
    "resume_load_per_core" => k(
      1.5,
      {
        min: 0,
        doc: "a busy builder returns once its load per core falls below this"
      }
    ),
    "substituters_declared" => k(
      nil,
      {
        type: :text,
        doc: "the substituters file to check; none is checked when unset"
      }
    ),
    "substituters_live" => k(
      "/var/run/tehai/substituters.conf",
      {doc: "the substituters that answered"}
    ),
    "substituters_state" => k(
      "/var/run/tehai/substituters.json",
      {doc: "the state record of the last substituter check"}
    ),
    "curl" => k("curl", {doc: "the curl binary"}),
    "route" => k(
      "route",
      {
        doc: "the program that names the interface an address is routed through: BSD route, or iproute2's ip"
      }
    ),
    "tunnel_interfaces" => k(
      "utun,tailscale,tun,ppp,wg,ipsec,gif,stf,zt",
      {
        doc: "interface name prefixes that are tunnels, comma separated; a locality=lan substituter reached through one is out"
      }
    ),
    "max_rtt_ms" => k(
      5,
      {
        min: 0,
        unit: "milliseconds",
        doc: "a locality=lan substituter whose TCP round trip is longer is out, unless its line sets its own"
      }
    ),
    "max_fetch_ms" => k(
      50,
      {
        min: 0,
        unit: "milliseconds",
        doc: "a locality=lan substituter whose narinfo request takes longer is out, unless its line sets its own"
      }
    ),
    "default_locality" => k(
      "lan",
      {
        doc: "the locality of a substituter line that declares none: lan, or any (up or down only)"
      }
    ),
    "probe_narinfo" => k(
      "00000000000000000000000000000000",
      {
        doc: "the store hash whose narinfo the throughput probe requests; a hit or a miss both answer"
      }
    ),
    "reload" => k(
      nil,
      {
        type: :text,
        doc: "the command, split on spaces, that restarts the nix daemon so it reads the live substituters; none is run when unset"
      }
    ),
    "ps" => k(
      "ps",
      {doc: "the ps binary the reload reads the daemon's age and clients from"}
    ),
    "daemon" => k(
      "nix-daemon",
      {doc: "the daemon's program name, as ps shows its basename"}
    )
  }
end

@doc """
config: tehai's settings as settei settles them: defaults, then the config file, then the environment, each bad value refused for its key alone and warned.

    procedure?(() -> config) #=> true
"""
def config()
  settei::settled("tehai", config_model)
end

@doc """
this_host: This machine's host name, as `hostname` prints it, or "" when it cannot run.

    string?(this_host) #=> true
"""
def this_host()
  cap = exec_capture("hostname") rescue nil
  if cap.nil?
    ""
  else
    trim(stdout_of(cap))
  end
end

@doc """
main: The daemon's entry point: its settings settled from its model. A bare "ssh" (PATH lookup) is the fallback, and the state says so. Substituters are checked only when substituters_declared names a file.

    procedure?(() -> main) #=> true
"""
def main()
  c = config
  r = run(
    c["declared"],
    c["live"],
    c["state"],
    c["timeout_s"],
    c["ssh"],
    c["max_handshake_ms"],
    {
      max: c["max_load_per_core"],
      resume: c["resume_load_per_core"],
      local: local_names(this_host)
    }
  )
  if is_empty(c["substituters_declared"]) == false
    run_substituters(
      c["substituters_declared"],
      c["substituters_live"],
      c["substituters_state"],
      c["timeout_s"],
      c["curl"],
      c["ssh"],
      link_of(c)
    )
  end
  r
end

# ── tests ────────────────────────────────────────────────────────────

@doc """
sample: the machines file the format tests read: a comment, two machines, a blank line and one malformed line.

    size(parse(sample)) #=> 3
"""
def sample()
  unlines(
    [
      "# declared by nix-darwin",
      "ssh-ng://builder@quero-builder-ssm aarch64-linux /Users/x/.ssh/key 8 1 kvm,big-parallel - -",
      "",
      "ssh://root@plo x86_64-linux - 8 8 - - -",
      "not-a-uri x86_64-linux"
    ]
  )
end

test "the machines format: comments and blanks skipped, fields read, a bad line refused alone"
  ms = parse(sample)
  assert size(ms) == 3
  q = ms[0]
  assert q[:host] == "quero-builder-ssm"
  assert q[:user] == "builder"
  assert q[:key] == "/Users/x/.ssh/key"
  # "-" is an empty field: no key.
  assert ms[1][:key].nil?
  assert ms[1][:host] == "plo"
  # The control: one malformed line is refused, and its siblings are not.
  assert ms[2][:ok] == false
  assert size(filter((m) -> m[:ok], ms)) == 2
  # The empty case.
  assert is_empty(parse("")) == true
end

test "the check is non-interactive, short, and opens the store protocol nix will use"
  ms = parse(sample)
  argv = probe_argv(ms[0], 2, "/usr/bin/ssh")
  assert first(argv) == "/usr/bin/ssh"
  assert contains(argv, "BatchMode=yes") == true
  assert contains(argv, "ConnectTimeout=2") == true
  assert take_n(reverse(argv), 3) ==
    %w[--stdio nix-daemon builder@quero-builder-ssm]
  assert contains(argv, "/Users/x/.ssh/key") == true
  assert take_n(reverse(probe_argv(ms[1], 2, "ssh")), 4) ==
    %w[--write --serve nix-store root@plo]
end

test "a remote-program query names the far side's program, and the host drops the query"
  m = machine("ssh-ng://u@cid?remote-program=/opt/sui/bin/nix-daemon aarch64-darwin - 8 1 - - -")
  assert m[:host] == "cid"
  assert m[:protocol] == :worker
  assert take_n(reverse(probe_argv(m, 2, "ssh")), 3) ==
    %w[--stdio /opt/sui/bin/nix-daemon u@cid]
  assert machine("ssh://h?compress=true x - 1 1 - - -")[:protocol] == :serve
  assert machine("ssh://h?compress=true x - 1 1 - - -")[:host] == "h"
end

test "only live machines are written, each line exactly as declared"
  ms = filter((m) -> m[:ok], parse(sample))
  checked = [
    kakehashi::tehai::checked(ms[0], [false, "Connection timed out"]),
    kakehashi::tehai::checked(ms[1], [true, "nix-store (Nix) 2.31.5"])
  ]
  assert live_text(checked) ==
    unlines(["ssh://root@plo x86_64-linux - 8 8 - - -"])
  # None live: an empty file, so nix builds locally rather than timing out.
  assert live_text([kakehashi::tehai::checked(ms[0], [false, "down"])]) == ""
end

test "since carries forward while a machine's state holds, and resets when it flips"
  ms = filter((m) -> m[:ok], parse(sample))
  c = checked(ms[1], [true, "ok"])
  first_run = states([c], [], 1000)
  assert first(first_run)[:since_ms] == 1000
  again = states([c], first_run, 2000)
  assert first(again)[:since_ms] == 1000
  assert first(again)[:checked_ms] == 2000
  flipped = states([checked(ms[1], [false, "gone"])], again, 3000)
  assert first(flipped)[:since_ms] == 3000
end

test "a run end to end, with a machine that cannot answer"
  dir = path_join(temp_dir("tehai-test"), "tehai-test")
  mkdir_p(dir)
  declared = path_join(dir, "machines")
  dead = fake_ssh(dir, "ssh", "echo 'Connection refused' >&2; exit 255")
  write_file(
    declared,
    unlines(["ssh://root@127.0.0.1 x86_64-linux - 1 1 - - -", "broken"])
  )
  r = run(
    declared,
    path_join(dir, "live"),
    path_join(dir, "state.json"),
    1,
    dead,
    0
  )
  assert read_file(path_join(dir, "live")) == ""
  assert size(r[:machines]) == 1
  assert first(r[:machines])[:up] == false
  assert first(r[:machines])[:detail] == "Connection refused"
  assert size(r[:refused]) == 1
  # The state file is JSON that reads back, and the next run keeps `since`:
  # still down, so the second run's since is the first run's.
  assert size(read_previous(path_join(dir, "state.json"))) == 1
  r2 = run(
    declared,
    path_join(dir, "live"),
    path_join(dir, "state.json"),
    1,
    dead,
    0
  )
  assert first(r2[:machines])[:since_ms] == first(r[:machines])[:since_ms]
  rm_rf(dir)
end

test "a missing ssh binary is named, and the state records which ssh ran"
  dir = path_join(temp_dir("tehai-ssh-test"), "tehai-ssh-test")
  mkdir_p(dir)
  declared = path_join(dir, "machines")
  write_file(
    declared,
    unlines(["ssh://root@127.0.0.1 x86_64-linux - 1 1 - - -"])
  )
  r = run(
    declared,
    path_join(dir, "live"),
    path_join(dir, "state.json"),
    1,
    "/nonexistent/ssh",
    0
  )
  m = first(r[:machines])
  assert m[:up] == false
  assert m[:detail] == "ssh could not be started: /nonexistent/ssh"
  assert r[:ssh] == "/nonexistent/ssh"
  assert contains?(
    read_file(path_join(dir, "state.json")),
    "\"ssh\":\"/nonexistent/ssh\""
  ) == true
  started = fake_ssh(dir, "ssh", "exit 255")
  r2 = run(
    declared,
    path_join(dir, "live"),
    path_join(dir, "state.json"),
    1,
    started,
    0
  )
  assert first(r2[:machines])[:detail] != "ssh could not be started: #{started}"
  rm_rf(dir)
end

@doc """
fake_ssh: a stand-in ssh the probe tests run: a script in `dir` named `name` whose body is `body`, made executable; its path.

    procedure?(fake_ssh) #=> true
"""
def fake_ssh(dir, name, body)
  path = path_join(dir, name)
  write_file(path, unlines(["#!/bin/sh", body]))
  exec_check("chmod", "+x", path)
  path
end

@doc """
probe_dir: a fresh scratch directory for one probe test, named after its label.

    procedure?(probe_dir) #=> true
"""
def probe_dir(label)
  fresh_dir("tehai-probe-#{label}")
end

@doc """
probe_target: the machine the probe tests aim at when ssh never starts: a host and user, no key.

    get(probe_target, :host) #=> "h"
"""
def probe_target()
  {host: "h", user: "u", key: nil}
end

@doc """
cache_target: The substituter the probe tests read: cid's sui origin, with
the priority query nix reads.

    get(cache_target, :host) #=> "cid:5001"
"""
def cache_target()
  substituter("http://cid:5001?priority=29 locality=any")
end

@doc """
lan_target: The substituter the locality tests read: plo's sui origin by its
LAN name, held to its LAN prefix.

    get(lan_target, :locality) #=> :lan
"""
def lan_target()
  substituter("http://peer.lan:5000?priority=30 locality=lan lan=192.168.1.0/24")
end

@doc """
fake_curl: A stand-in curl the probe tests run: a script in `dir` named
`name` whose body is `body`, made executable; its path.

    ends_with?(fake_curl(probe_dir("doc"), "curl", "exit 0"), "/curl") #=> true
"""
def fake_curl(dir, name, body)
  fake_ssh(dir, name, body)
end

test "substituters: the URL is kept as written, the probe drops the query, a bad line is refused alone"
  ss = parse_substituters(
    unlines(
      [
        "# peers",
        "http://cid:5001 locality=any",
        "",
        "http://cid.bravo.pleme.internal:5001?priority=29 locality=any",
        "ssh://cid"
      ]
    )
  )
  assert size(ss) == 3
  assert ss[0][:host] == "cid:5001"
  assert ss[1][:line] == "http://cid.bravo.pleme.internal:5001?priority=29"
  assert ss[1][:base] == "http://cid.bravo.pleme.internal:5001"
  assert ss[2][:ok] == false
  assert last(cache_info_argv(ss[1], 2, "/usr/bin/curl")) ==
    "http://cid.bravo.pleme.internal:5001/nix-cache-info"
  assert contains(cache_info_argv(ss[1], 2, "c"), "--connect-timeout") == true
end

test "substituters: only the live ones are written, as one extra-substituters line"
  ss = parse_substituters(unlines(%w[http://a:1 http://b:2?priority=29]))
  checked = [
    kakehashi::tehai::checked(ss[0], [false, "Connection timed out"]),
    kakehashi::tehai::checked(ss[1], [true, "StoreDir: /nix/store"])
  ]
  assert substituters_text(checked) ==
    unlines(["extra-substituters = http://b:2?priority=29"])
  # None live: an empty fragment, so nix lists no peer at all.
  assert substituters_text(
    [kakehashi::tehai::checked(ss[0], [false, "down"])]
  ) == ""
end

test "probe_substituter is up only when the far side answers as a nix cache"
  dir = probe_dir("cache")
  up = fake_curl(dir, "up", "printf 'StoreDir: /nix/store\\nPriority: 30\\n'")
  assert probe_substituter(cache_target, 1, up, "ssh") ==
    [true, "StoreDir: /nix/store"]
  page = fake_curl(dir, "page", "echo '<html>'")
  assert first(probe_substituter(cache_target, 1, page, "ssh")) == false
  down = fake_curl(
    dir,
    "down",
    "echo 'curl: (28) Connection timed out after 1001 milliseconds' >&2; exit 28"
  )
  assert probe_substituter(cache_target, 1, down, "ssh") ==
    [false, "curl: (28) Connection timed out after 1001 milliseconds"]
  assert probe_substituter(cache_target, 1, "/nonexistent/curl", "ssh") ==
    [false, "curl could not be started: /nonexistent/curl"]
  rm_rf(dir)
end

test "an ssh-ng substituter is probed as a builder: its user, host, key and remote program from the URL"
  url = "ssh-ng://root@cid?ssh-key=/var/root/.ssh/nix_builder_ed25519&remote-program=/run/current-system/sw/bin/nix-daemon&priority=30"
  s = substituter("#{url} locality=any")
  assert s[:ok] == true
  assert s[:line] == url
  assert s[:host] == "cid"
  assert s[:transport] == :ssh
  assert s[:machine][:user] == "root"
  assert s[:machine][:key] == "/var/root/.ssh/nix_builder_ed25519"
  assert s[:machine][:protocol] == :worker
  assert remote_command(s[:machine]) ==
    %w[/run/current-system/sw/bin/nix-daemon --stdio]
  assert substituter("ssh-ng://cid locality=any")[:machine][:key].nil? == true
  assert substituter("http://cid:5001 locality=any")[:transport] == :http
end

test "probe_substituter takes an ssh-ng substituter live only on the worker handshake, never through curl"
  dir = probe_dir("ssh-sub")
  s = substituter("ssh-ng://root@cid?ssh-key=/k&priority=30 locality=any")
  seen = path_join(dir, "argv")
  ssh = fake_ssh(
    dir,
    "ssh",
    "echo \"$*\" > #{seen}; head -c 8 > /dev/null; #{worker_reply}"
  )
  assert probe_substituter(s, 2, "/nonexistent/curl", ssh) ==
    [true, "worker protocol 1.38"]
  argv = read_file(seen)
  assert includes(argv, "-i /k root@cid nix-daemon --stdio") == true
  quiet = fake_ssh(dir, "quiet", "exit 0")
  assert first(probe_substituter(s, 2, "/nonexistent/curl", quiet)) == false
  checked = [kakehashi::tehai::checked(s, [true, "worker protocol 1.38"])]
  assert substituters_text(checked) ==
    unlines(["extra-substituters = ssh-ng://root@cid?ssh-key=/k&priority=30"])
  rm_rf(dir)
end

test "a substituter run end to end: a dead peer is left out and named in the state"
  dir = probe_dir("subs-run")
  declared = path_join(dir, "substituters")
  write_file(declared, unlines(["http://127.0.0.1:1 locality=any", "broken"]))
  r = run_substituters(
    declared,
    path_join(dir, "substituters.conf"),
    path_join(dir, "substituters.json"),
    1,
    "curl",
    "ssh"
  )
  assert read_file(path_join(dir, "substituters.conf")) == ""
  assert first(r[:machines])[:up] == false
  assert size(r[:refused]) == 1
  assert size(read_previous(path_join(dir, "substituters.json"))) == 1
  rm_rf(dir)
end

@doc """
worker_target: the ssh-ng:// machine the probe tests use to speak the worker protocol.

    get(worker_target, :protocol) #=> :worker
"""
def worker_target()
  machine("ssh-ng://u@h aarch64-darwin - 1 1 - - -")
end

@doc """
serve_target: the ssh:// machine the probe tests use to speak the serve protocol.

    get(serve_target, :protocol) #=> :serve
"""
def serve_target()
  machine("ssh://u@h aarch64-darwin - 1 1 - - -")
end

@doc """
worker_reply: the shell a fake ssh runs to answer the worker handshake: the oixd magic, then protocol 1.38.

    starts_with?(worker_reply, "printf 'oixd") #=> true
"""
def worker_reply()
  "printf 'oixd\\000\\000\\000\\000\\046\\001\\000\\000\\000\\000\\000\\000'"
end

@doc """
serve_reply: the shell a fake ssh runs to answer the serve handshake: the serve magic, then protocol 2.7.

    starts_with?(serve_reply, "printf '\\313\\356") #=> true
"""
def serve_reply()
  "printf '\\313\\356\\122\\124\\000\\000\\000\\000\\007\\002\\000\\000\\000\\000\\000\\000'"
end

test "probe is up only when the far side answers the worker handshake, and names its version"
  dir = probe_dir("worker")
  seen = path_join(dir, "stdin")
  ssh = fake_ssh(dir, "ssh", "head -c 8 > #{seen}; #{worker_reply}")
  assert probe(worker_target, 2, ssh) == [true, "worker protocol 1.38"]
  assert read_file(seen) == "cxin\u{0}\u{0}\u{0}\u{0}"
  rm_rf(dir)
end

test "probe is up only when the far side answers the serve handshake, and names its version"
  dir = probe_dir("serve")
  ssh = fake_ssh(dir, "ssh", "head -c 8 > /dev/null; #{serve_reply}")
  assert probe(serve_target, 2, ssh) == [true, "serve protocol 2.7"]
  rm_rf(dir)
end

test "a far side whose nix answers --version but not the store protocol is down"
  dir = probe_dir("version-only")
  version = fake_ssh(dir, "version", "echo 'nix-store (Nix) 2.31.5'")
  assert probe(worker_target, 2, version) ==
    [false, "no worker protocol handshake"]
  refused = fake_ssh(
    dir,
    "refused",
    "echo \"error: unexpected argument '--stdio' found\" >&2; exit 2"
  )
  assert probe(worker_target, 2, refused) ==
    [false, "error: unexpected argument '--stdio' found"]
  assert first(probe(serve_target, 2, fake_ssh(dir, "wrong", worker_reply))) ==
    false
  rm_rf(dir)
end

test "probe is down with the last non-empty line of stderr when ssh fails"
  dir = probe_dir("denied")
  ssh = fake_ssh(
    dir,
    "ssh",
    "echo 'first' >&2; echo 'Permission denied' >&2; echo >&2; exit 255"
  )
  assert probe(worker_target, 2, ssh) == [false, "Permission denied"]
  quiet = fake_ssh(dir, "quiet", "exit 0")
  assert probe(worker_target, 2, quiet) ==
    [false, "no worker protocol handshake"]
  rm_rf(dir)
end

test "probe names an ssh it could not start and never raises"
  assert probe(probe_target, 2, "/nonexistent/ssh") ==
    [false, "ssh could not be started: /nonexistent/ssh"]
  assert probe(probe_target, 2, "") == [false, "ssh could not be started: "]
end

test "probe hands ssh the argv that probe_argv builds"
  dir = probe_dir("argv")
  seen = path_join(dir, "argv")
  ssh = fake_ssh(dir, "ssh", "echo \"$*\" > #{seen}; #{worker_reply}")
  m = machine("ssh-ng://u@h aarch64-darwin /k 1 1 - - -")
  assert first(probe(m, 3, ssh)) == true
  assert contains?(read_file(seen), "ConnectTimeout=3")
  assert contains?(read_file(seen), "-i /k u@h nix-daemon --stdio")
  rm_rf(dir)
end

test "the handshake magics are cppnix's: cxin/oixd for the worker protocol, 0x390c9deb/0x5452eecb for serve"
  assert handshake(:worker)[:hello] == [99, 120, 105, 110, 0, 0, 0, 0]
  assert handshake(:worker)[:reply] == [111, 105, 120, 100, 0, 0, 0, 0]
  assert handshake(:serve)[:hello] == [235, 157, 12, 57, 0, 0, 0, 0]
  assert handshake(:serve)[:reply] == [203, 238, 82, 84, 0, 0, 0, 0]
end

test "the model keeps every environment name and default the daemon read by hand, and a bad value is refused for its key alone"
  m = config_model
  assert map((r) -> settei::env_name("tehai", r[:path]), settei::knobs(m)) ==
    %w[
      TEHAI_CURL
      TEHAI_DAEMON
      TEHAI_DECLARED
      TEHAI_DEFAULT_LOCALITY
      TEHAI_LIVE
      TEHAI_MAX_FETCH_MS
      TEHAI_MAX_HANDSHAKE_MS
      TEHAI_MAX_LOAD_PER_CORE
      TEHAI_MAX_RTT_MS
      TEHAI_PROBE_NARINFO
      TEHAI_PS
      TEHAI_RELOAD
      TEHAI_RESUME_LOAD_PER_CORE
      TEHAI_ROUTE
      TEHAI_SSH
      TEHAI_STATE
      TEHAI_SUBSTITUTERS_DECLARED
      TEHAI_SUBSTITUTERS_LIVE
      TEHAI_SUBSTITUTERS_STATE
      TEHAI_TIMEOUT_S
      TEHAI_TUNNEL_INTERFACES
    ]
  d = settei::defaults_of(m)
  assert [
    d["declared"],
    d["live"],
    d["state"],
    d["timeout_s"],
    d["ssh"],
    d["max_handshake_ms"]
  ] ==
    [
      "/etc/nix/machines",
      "/var/run/tehai/machines",
      "/var/run/tehai/state.json",
      2,
      "ssh",
      0
    ]
  assert [
    d["substituters_declared"],
    d["substituters_live"],
    d["substituters_state"],
    d["curl"]
  ] ==
    [
      nil,
      "/var/run/tehai/substituters.conf",
      "/var/run/tehai/substituters.json",
      "curl"
    ]
  s = settei::settle(
    "tehai",
    m,
    nil,
    settei::env_of(
      {
        "TEHAI_TIMEOUT_S" => "soon",
        "TEHAI_SSH" => "/run/ssh",
        "TEHAI_MAX_HANDSHAKE_MS" => "-1"
      }
    )
  )
  assert s[:config]["ssh"] == "/run/ssh"
  assert s[:config]["timeout_s"] == 2
  assert s[:config]["max_handshake_ms"] == 0
  assert map((r) -> r[:key], s[:refusals]) == %w[max_handshake_ms timeout_s]
  assert [d["max_load_per_core"], d["resume_load_per_core"]] == [2.0, 1.5]
  t = settei::settle(
    "tehai",
    m,
    nil,
    settei::env_of(
      {"TEHAI_MAX_LOAD_PER_CORE" => "4", "TEHAI_RESUME_LOAD_PER_CORE" => "-1"}
    )
  )
  assert t[:config]["max_load_per_core"] == 4.0
  assert t[:config]["resume_load_per_core"] == 1.5
  assert map((r) -> r[:key], t[:refusals]) == ["resume_load_per_core"]
end

@doc """
load_ssh: a stand-in ssh that answers the worker handshake as nix-daemon and
prints `load` as load_command's output otherwise; its path.

    procedure?(load_ssh) #=> true
"""
def load_ssh(dir, name, load)
  fake_ssh(
    dir,
    name,
    "case \"$*\" in *nix-daemon*) head -c 8 > /dev/null; #{worker_reply};; *) printf '#{load}';; esac"
  )
end

@doc """
load_bounds: the load bounds the tests judge by: tehai's defaults, with ryn as this machine.

    load_bounds[:max] #=> 2.0
"""
def load_bounds()
  {max: 2.0, resume: 1.5, local: local_names("ryn.bravo.pleme.internal")}
end

test "the load reads from darwin's sysctl and linux's /proc/loadavg, and nothing else"
  assert parse_load(unlines(["{ 189.40 180.02 170.11 }", "10"])) ==
    {load: 189.4, cores: 10}
  assert parse_load(unlines(["0.52 0.58 0.59 1/234 5678", "8"])) ==
    {load: 0.52, cores: 8}
  assert parse_load("").nil?
  assert parse_load("10").nil?
  assert parse_load(unlines(["Permission denied", "10"])).nil?
  assert parse_load(unlines(["{ 1.0 1.0 1.0 }", "ten"])).nil?
  assert parse_load(unlines(["{ 1.0 1.0 1.0 }", "0"])).nil?
  assert parse_load(unlines(%w[nan 4])).nil?
end

test "a machine above the load bound is busy and named, one below it is kept"
  up = [true, "worker protocol 1.38"]
  assert loaded(up, {load: 189, cores: 10}, false, 2.0, 1.5) ==
    [false, "busy: load 18.9/core", true]
  assert loaded(up, {load: 21, cores: 10}, false, 2.0, 1.5) ==
    [false, "busy: load 2.1/core", true]
  assert loaded(up, {load: 20, cores: 10}, false, 2.0, 1.5) ==
    [true, "worker protocol 1.38, load 2.0/core"]
  assert loaded(up, {load: 189, cores: 10}, false, 0, 1.5) == up
  assert loaded(up, :stalled, false, 0, 1.5) == up
  assert loaded([false, "down"], {load: 189, cores: 10}, false, 2.0, 1.5) ==
    [false, "down"]
end

test "a busy machine returns only below the resume bound"
  up = [true, "worker protocol 1.38"]
  assert first(loaded(up, {load: 18, cores: 10}, true, 2.0, 1.5)) == false
  assert first(loaded(up, {load: 18, cores: 10}, false, 2.0, 1.5)) == true
  assert first(loaded(up, {load: 15, cores: 10}, true, 2.0, 1.5)) == false
  assert first(loaded(up, {load: 14, cores: 10}, true, 2.0, 1.5)) == true
  assert busy?(2.5, true, 2.0, 3.0) == true
  assert busy?(1.9, true, 2.0, 3.0) == false
  assert was_busy?([{line: "a", busy: true}], "a") == true
  assert was_busy?([{line: "a", busy: false}], "a") == false
  assert was_busy?([], "a") == false
  assert loaded(up, nil, true, 2.0, 1.5) ==
    [false, "busy: load unread since busy", true]
  assert loaded(up, :stalled, true, 2.0, 1.5) ==
    [false, "busy: load read timed out after handshake", true]
  assert stalled_or_parsed(true, -1, unlines(["{ 0.1 0.1 0.1 }", "10"])) ==
    :stalled
  assert stalled_or_parsed(false, 255, "") == :stalled
  assert stalled_or_parsed(false, 0, unlines(["{ 0.1 0.1 0.1 }", "10"])) ==
    {load: 0.1, cores: 10}
  assert stalled_or_parsed(false, 1, "restricted").nil?
end

test "the load is read over the probe's ssh, one sh -c word on the far side"
  m = machine("ssh-ng://u@cid x /k 1 1 - - -")
  argv = load_argv(m, 3, "/usr/bin/ssh")
  assert take_n(argv, 3) == %w[/usr/bin/ssh -o BatchMode=yes]
  assert contains(argv, "ConnectTimeout=3") == true
  assert take_n(reverse(argv), 4) ==
    reverse(concat_lists(["u@cid"], load_command))
  assert ssh_argv(m, 3, "/usr/bin/ssh", ["x"]) ==
    concat_lists(take_n(argv, size(argv) - 3), ["x"])
  assert size(load_command) == 3
  assert number_or_nil("18.9") == 18.9
  assert number_or_nil("{").nil?
  assert number_or_nil("nan").nil?
  assert per_core({load: 189, cores: 10}) == "18.9"
  assert per_core({load: 20, cores: 10}) == "2.0"
end

test "read_load reads a far side's load, and nil when ssh cannot start", {
  kind: :integration,
  allow: %i[filesystem process]
}
  dir = probe_dir("load-read")
  hot = load_ssh(dir, "hot", "{ 190.0 180.0 170.0 }\\n10\\n")
  assert read_load(worker_target, 2, hot) == {load: 190.0, cores: 10}
  assert read_load(worker_target, 1, "/nonexistent/ssh").nil? == true
  rm_rf(dir)
end

test "a load that does not parse keeps the handshake's verdict", {
  kind: :integration,
  allow: %i[filesystem process]
}
  dir = probe_dir("load-garbled")
  up = [true, "worker protocol 1.38"]
  garbled = load_ssh(dir, "garbled", "This account is restricted\\n")
  assert judged(worker_target, up, [], 1, garbled, load_bounds) == up
  assert judged(worker_target, up, [], 1, "/nonexistent/ssh", load_bounds) == up
  rm_rf(dir)
end

test "a load read that times out after the handshake is busy", {
  kind: :integration,
  allow: %i[filesystem process]
}
  dir = probe_dir("load-stalled")
  up = [true, "worker protocol 1.38"]
  hung = fake_ssh(dir, "hung", "sleep 10")
  assert judged(worker_target, up, [], 1, hung, load_bounds) ==
    [false, "busy: load read timed out after handshake", true]
  dropped = fake_ssh(dir, "dropped", "echo 'Connection closed' >&2; exit 255")
  assert judged(worker_target, up, [], 1, dropped, load_bounds) ==
    [false, "busy: load read timed out after handshake", true]
  assert read_load(worker_target, 1, hung) == :stalled
  rm_rf(dir)
end

test "this machine is never busy, and a busy far side is", {
  kind: :integration,
  allow: %i[filesystem process]
}
  dir = probe_dir("load-local")
  up = [true, "worker protocol 1.38"]
  hot = load_ssh(dir, "hot", "{ 190.0 180.0 170.0 }\\n10\\n")
  local = machine("ssh-ng://u@ryn aarch64-darwin - 1 1 - - -")
  assert judged(local, up, [], 2, hot, load_bounds) == up
  long = machine("ssh-ng://u@ryn.bravo.pleme.internal x - 1 1 - - -")
  assert judged(long, up, [], 2, hot, load_bounds) == up
  assert judged(worker_target, up, [], 2, hot, load_bounds) ==
    [false, "busy: load 19.0/core", true]
  assert judged(worker_target, up, [], 2, hot, nil) == up
  me = this_host
  assert string?(me) == true
  assert local?({host: "localhost"}, local_names(me)) == true
  assert local?({host: "ryn"}, local_names("")) == false
  rm_rf(dir)
end

test "a run leaves a busy builder out until its load falls below resume", {
  kind: :integration,
  allow: %i[clock filesystem process]
}
  dir = probe_dir("load-run")
  declared = path_join(dir, "machines")
  write_file(declared, unlines(["ssh-ng://u@cid aarch64-darwin - 1 1 - - -"]))
  live = path_join(dir, "live")
  state = path_join(dir, "state.json")
  go = fn(load)
    run(declared, live, state, 2, load_ssh(dir, "ssh", load), 0, load_bounds)
  end
  r = go("{ 189.0 1 1 }\\n10\\n")
  assert read_file(live) == ""
  assert first(r[:machines])[:detail] == "busy: load 18.9/core"
  assert first(r[:machines])[:busy] == true
  assert contains?(read_file(state), "\"busy\":true") == true
  r2 = go("{ 18.0 1 1 }\\n10\\n")
  assert read_file(live) == ""
  assert first(r2[:machines])[:since_ms] == first(r[:machines])[:since_ms]
  r3 = go("{ 14.0 1 1 }\\n10\\n")
  assert read_file(live) ==
    unlines(["ssh-ng://u@cid aarch64-darwin - 1 1 - - -"])
  assert first(r3[:machines])[:detail] == "worker protocol 1.38, load 1.4/core"
  assert first(r3[:machines])[:busy] == false
  rm_rf(dir)
end

@doc """
lan_curl: A stand-in curl that answers `nix-cache-info` and a narinfo miss
from `ip`, with curl's metered last line: a 0.002 s name lookup, then the
given connect and total times in seconds; its path.

    procedure?(lan_curl) #=> true
"""
def lan_curl(dir, name, ip, connect, total)
  fake_curl(
    dir,
    name,
    "case \"$*\" in *nix-cache-info*) printf 'StoreDir: /nix/store\\nPriority: 31\\n\\n200 #{ip} 0.002 #{connect} #{total}';; *) printf '\\n404 #{ip} 0.002 #{connect} #{total}';; esac"
  )
end

@doc """
lan_route: A stand-in BSD route that names `iface` for every address; its path.

    procedure?(lan_route) #=> true
"""
def lan_route(dir, iface)
  fake_ssh(
    dir,
    "route-#{iface}",
    "echo '   route to: x'; echo '  interface: #{iface}'"
  )
end

@doc """
lan_run: One substituter run over lan_target's line with a stand-in curl and route, no reload; the record.

    procedure?(lan_run) #=> true
"""
def lan_run(dir, curl, route)
  declared = path_join(dir, "substituters")
  write_file(declared, unlines([lan_target_line]))
  run_substituters(
    declared,
    path_join(dir, "substituters.conf"),
    path_join(dir, "substituters.json"),
    1,
    curl,
    "ssh",
    assoc(default_link, :route, route)
  )
end

@doc """
lan_target_line: The declared line of lan_target.

    starts_with?(lan_target_line, "http://peer.lan") #=> true
"""
def lan_target_line()
  "http://peer.lan:5000?priority=30 locality=lan lan=192.168.1.0/24"
end

test "locality: a lan substituter reached through a tunnel is out, and the state says why", {
  kind: :integration,
  allow: %i[clock filesystem process]
}
  dir = probe_dir("lan-tunnel")
  r = lan_run(
    dir,
    lan_curl(dir, "curl", "10.8.0.7", "0.003", "0.006"),
    lan_route(dir, "utun5")
  )
  assert read_file(path_join(dir, "substituters.conf")) == ""
  assert first(r[:machines])[:up] == false
  assert first(r[:machines])[:detail] == "tunnel: 10.8.0.7 via utun5"
  assert contains?(
    read_file(path_join(dir, "substituters.json")),
    "tunnel: 10.8.0.7 via utun5"
  ) == true
  rm_rf(dir)
end

test "locality: a lan substituter on the LAN but slow is out", {
  kind: :integration,
  allow: %i[clock filesystem process]
}
  dir = probe_dir("lan-slow")
  en0 = lan_route(dir, "en0")
  r = lan_run(dir, lan_curl(dir, "far", "192.168.1.3", "0.030", "0.034"), en0)
  assert read_file(path_join(dir, "substituters.conf")) == ""
  assert first(r[:machines])[:detail] == "slow: rtt 28.0 ms > 5 ms via en0"
  r2 = lan_run(dir, lan_curl(dir, "thin", "192.168.1.3", "0.005", "0.200"), en0)
  assert read_file(path_join(dir, "substituters.conf")) == ""
  assert first(r2[:machines])[:detail] ==
    "slow: narinfo 198.0 ms > 50 ms via en0"
  r3 = lan_run(dir, lan_curl(dir, "off", "10.1.2.3", "0.003", "0.006"), en0)
  assert first(r3[:machines])[:detail] ==
    "off LAN: 10.1.2.3 via en0 is in none of 192.168.1.0/24"
  rm_rf(dir)
end

test "locality: a lan substituter on the LAN and fast is in", {
  kind: :integration,
  allow: %i[clock filesystem process]
}
  dir = probe_dir("lan-fast")
  r = lan_run(
    dir,
    lan_curl(dir, "curl", "192.168.1.3", "0.005", "0.009"),
    lan_route(dir, "en0")
  )
  assert read_file(path_join(dir, "substituters.conf")) ==
    unlines(["extra-substituters = http://peer.lan:5000?priority=30"])
  assert first(r[:machines])[:up] == true
  assert first(r[:machines])[:detail] ==
    "lan: via en0, rtt 3.0 ms, narinfo 7.0 ms"
  assert r[:changed] == true
  again = lan_run(
    dir,
    lan_curl(dir, "curl2", "192.168.1.3", "0.005", "0.009"),
    lan_route(dir, "en0")
  )
  assert again[:changed] == false
  rm_rf(dir)
end

test "locality: lan is the default, needs a prefix, and a bad field is refused for its line alone"
  ss = parse_substituters(
    unlines(
      [
        "http://plo:5000",
        "http://plo:5000 locality=lan lan=192.168.1.0/24,10.0.0.0/8 max_rtt_ms=3",
        "http://plo:5000 locality=near",
        "http://plo:5000 lan=192.168.1.0/40",
        "http://plo:5000 speed=fast",
        "ssh-ng://root@cid lan=192.168.60.0/24",
        "http://rio:5000 locality=any"
      ]
    )
  )
  assert map((s) -> s[:ok], ss) ==
    [false, true, false, false, false, false, true]
  assert ss[0][:why] ==
    "locality=lan needs lan=<prefix>: no LAN prefix is declared"
  assert ss[1][:locality] == :lan
  assert ss[1][:lan] == %w[192.168.1.0/24 10.0.0.0/8]
  assert ss[1][:max_rtt_ms] == 3
  assert ss[6][:locality] == :any
  assert on_lan?("10.9.9.9", ss[1][:lan]) == true
end

test "default_locality any keeps a bare line an up/down check, as before locality existed"
  assert parse_substituters("http://rio:5000", :any)[0][:locality] == :any
  assert parse_substituters("http://rio:5000")[0][:ok] == false
  assert get(
    link_of(
      assoc(settei::defaults_of(config_model), "default_locality", "any")
    ),
    :default_locality
  ) == :any
  assert default_link[:default_locality] == :lan
end

test "reload: the daemon is restarted only when it is behind the live file and serves no client", {
  kind: :integration,
  allow: %i[clock filesystem process]
}
  dir = probe_dir("reload")
  live = path_join(dir, "substituters.conf")
  write_file(live, unlines(["extra-substituters = http://x"]))
  marker = path_join(dir, "reloaded")
  reload = fake_ssh(dir, "reload", "touch #{marker}")
  old = fake_ssh(
    dir,
    "ps-old",
    "echo '39880 1 1-00:00:00 /nix/store/x/bin/nix-daemon'"
  )
  busy = fake_ssh(
    dir,
    "ps-busy",
    "echo '39880 1 1-00:00:00 /nix/store/x/bin/nix-daemon'; echo '7055 39880 01:00 /nix/store/x/bin/nix-daemon'"
  )
  fresh = fake_ssh(
    dir,
    "ps-fresh",
    "echo '39880 1 00:00 /nix/store/x/bin/nix-daemon'"
  )
  left = fake_ssh(
    dir,
    "ps-left",
    "echo '95069 1 1-00:00:00 /nix/store/x/bin/nix-daemon'; echo '62355 1 00:00 /nix/store/x/bin/nix-daemon'; echo '7 900 00:00 /nix/store/x/bin/nix-daemon'"
  )
  link = (ps) -> assoc(assoc(default_link, :ps, ps), :reload, [reload])
  assert reload_daemon(live, link(left), now_ms + 5000)[:action] == "current"
  assert path_exists(marker) == false
  assert reload_daemon(live, link(busy), now_ms)[:action] == "pending"
  assert path_exists(marker) == false
  assert reload_daemon(live, link(old), now_ms)[:action] == "reloaded"
  assert path_exists(marker) == true
  assert reload_daemon(live, link(fresh), now_ms + 5000)[:action] == "current"
  assert reload_daemon(live, default_link, now_ms)[:action] == "off"
  rm_rf(dir)
end

test "config settles tehai's model: the defaults when no file and no TEHAI_ variable set it"
  c = config
  assert c["timeout_s"] >= 1
  assert size(map_entries(c)) ==
    size(map_entries(settei::defaults_of(config_model)))
end

@doc """
timed: a narinfo answer as `metered` gives one: its HTTP code, its round trip and its fetch time in milliseconds.

    timed("200", 3, 7)[:fetch_ms] #=> 7
"""
def timed(code, rtt_ms, fetch_ms)
  {code:, ip: "192.168.1.3", rtt_ms:, fetch_ms:, body: "", err: ""}
end

test "timing: no curl, a bad code, a slow round trip and a slow narinfo are each named"
  s = {max_rtt_ms: 5, max_fetch_ms: 20}
  verdict = (nar) -> timing_verdict(s, timed("200", 9, 9), nar, "en0", {})
  assert verdict(nil) ==
    [false, "narinfo did not answer: curl could not be started"]
  assert verdict(timed("500", 1, 1)) ==
    [false, "narinfo did not answer: HTTP 500"]
  assert verdict(assoc(timed("000", 0, 0), :err, "refused")) ==
    [false, "narinfo did not answer: refused"]
  assert verdict(timed("200", 8, 9)) == [false, "slow: rtt 8 ms > 5 ms via en0"]
  assert verdict(timed("404", 3, 30)) ==
    [false, "slow: narinfo 30 ms > 20 ms via en0"]
  assert first(verdict(timed("404", 3, 7))) == true
end

test "a requirement field with no value, no prefix, a negative bound or no meaning is refused"
  why = (kv) -> requirement_field(kv, {})[:why]
  assert why("lan=") == "lan= names no prefix"
  assert why("locality") == "locality is lan or any, not "
  assert why("max_rtt_ms=-1") ==
    "max_rtt_ms is a whole number of milliseconds, not -1"
  assert requirement_field("max_fetch_ms=9", {}) == {max_fetch_ms: 9}
end

test "a route that was not read, a tunnel and an address off the LAN are each out"
  link = {tunnels: ["utun"]}
  s = {lan: ["192.168.1.0/24"]}
  assert route_verdict(s, "192.168.1.3", nil, link)[1] ==
    "no route read for 192.168.1.3"
  assert first(route_verdict(s, "10.0.0.1", "en0", link)) == false
  assert route_verdict(s, "192.168.1.3", "en0", link).nil?
end

test "a word that is no number is nil, and a machine with no user is reached by its host"
  assert number_or_nil("fast").nil?
  assert number_or_nil("1.5") == 1.5
  argv = ssh_argv({host: "h", user: nil, key: "/k"}, 2, ["ssh"], ["true"])
  assert last(argv) == "true"
  assert contains(argv, "h")
  assert contains(argv, "/k")
end

test "a declared reload is split into its words"
  c = assoc(settei::defaults_of(config_model), "reload", "systemctl restart x")
  assert link_of(c)[:reload] == %w[systemctl restart x]
end

test "a daemon with no process in the list is not there"
  assert daemon_of("", "nix-daemon").nil?
  assert daemon_of(unlines(["1 0 01:00 sshd"]), "nix-daemon").nil?
end

test "a state that is absent, or is no JSON, carries nothing forward", {
  kind: :integration,
  allow: [:filesystem]
}
  dir = probe_dir("previous")
  assert read_previous(path_join(dir, "none.json")) == []
  write_file(path_join(dir, "torn.json"), "{\"machines\": [")
  assert read_previous(path_join(dir, "torn.json")) == []
  rm_rf(dir)
end
