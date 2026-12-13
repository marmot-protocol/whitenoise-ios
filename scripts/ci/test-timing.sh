# Sourced by the opt-in test run and its separate CI trace collection step.
# Use Unix seconds throughout so log arrivals and GateTrace dates share a clock.
start_timing() {
  mkdir -p "$WN_TEST_TIMING_DIR"
  timing_dir=$(mktemp -d "$WN_TEST_TIMING_DIR/wn-timing.XXXXXX")
  report_dir="$timing_dir/report"
  mkdir "$report_dir"
  echo "==> timing directory: $timing_dir"
  export TEST_RUNNER_WN_TEST_GATE_TRACE=1

  # Multiline argument values can look exactly like test events. Only export
  # identifiers declared in the test target, never parameter labels or values.
  find whitenoise-iosTests -type f -name '*.swift' -exec perl -ne '
    print "Test $1\n" if /^\s*(?:\@.*?\s+)?(?:\w+\s+)*func\s+(\w+)\s*\(/;
    print "Suite $1\n" if /^\s*(?:\@.*?\s+)?(?:\w+\s+)*(?:struct|class|enum)\s+(\w+)\b/;
  ' {} + > "$timing_dir/identifiers"

  # One process owns the sampling loop so stopping it never waits for a sleep.
  perl -MTime::HiRes=time -e '
    $| = 1;
    while (1) {
      printf "\n%.3f\n", time;
      system("sysctl -n vm.swapusage");
      system("memory_pressure -Q | tail -1");
      system("df -h / | tail -1");
      system("ps -A -c -r -o %cpu,rss,state,comm | head -8");
      sleep 30;
    }
  ' > "$report_dir/probe.log" 2>&1 &
  probe_pid=$!
  trap finish_timing EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

timing_event() {
  perl -MTime::HiRes=time -e 'printf "%.3f %s\n", time, $ARGV[0]' "$1" >> "$report_dir/phases.log" ||
    echo "warning: could not record $1" >&2
}

# Timestamp before xcbeautify buffers output. Keep raw lines private and export
# only named events, test identifiers and numeric build statistics to CI.
stamp_output() {
  perl -MTime::HiRes=time -e '
    use strict;
    use warnings;
    my ($raw_path, $events_path, $phase) = @ARGV;
    my $build = $phase =~ /^build-for-testing/;
    open my $raw, ">", $raw_path or die "$raw_path: $!";
    open my $events, ">", $events_path or die "$events_path: $!";
    select((select($events), $| = 1)[0]);
    select((select($raw), $| = 1)[0]);
    $| = 1;
    my %seen;
    my %names;
    if (!$build) {
      open my $ids, "<", $ARGV[3] or die "reading test identifiers: $!";
      while (<$ids>) { chomp; $names{$_} = $_ }
      close $ids;
    }
    my $summary = 0;
    my $last_output = 0;
    my $marker = qr/(?:◇|✔|✘|━)/;
    my $duration = qr/(?:passed|failed) after \d+(?:\.\d+)? seconds?/;
    my $suffix = qr/(?: with \d+ (?:known )?issues?)?\.\s*$/;
    while (<STDIN>) {
      my $now = time;
      printf $raw "%.3f %s", $now, $_ or die "writing raw log: $!";
      print;
      my $event;
      if ($. == 1) {
        printf $events "%.3f first output\n", $now;
        $last_output = $now;
      }
      if (!$build && /$marker Test case passing\b/) {
        $event = "parameterized case";
      } elsif (/$marker (Test run started|Test run with \d+ tests?(?: in \d+ suites?)? $duration)$suffix/) {
        $event = $1;
      } elsif ($summary && /^\s*([\w.-]+(?: +[\w.-]+)*\s+\(\d+ tasks?\)\s+\|\s+[\d.]+ seconds?)\s*$/) {
        $event = $1;
      } elsif ($build && /^Build Timing Summary/) {
        $summary = 1;
        $event = "Build Timing Summary";
      } elsif (/^SwiftCompile .*\(in target \x27(whitenoise-ios(?:Tests)?)\x27/) {
        $event = "first SwiftCompile $1" unless $seen{$1}++;
      } elsif (/^(Resolve Package Graph|Resolved source packages|ComputeTargetDependencyGraph|CreateBuildDescription|SwiftCompile|Ld)\b/) {
        $event = $1 unless $seen{$1}++;
      } elsif (/^Testing started\s*$/) {
        $event = "Testing started";
      } elsif (/^[\d: .+-]+ whitenoise-ios\[\d+:\d+\] /) {
        $event = "first test host output" unless $seen{host}++;
        if (/com\.apple\.app_launch_measurement\.(FirstFramePresentationMetric|ExtendedLaunchMetrics)\s*$/) {
          $event .= " $1" if defined $event;
          $event //= "host reported $1";
        }
      } elsif (/^(Test Suite \x27All tests\x27 (?:started|passed|failed) at [\d: .-]+)/) {
        $event = $1;
      } elsif ($build && /(\d+ hits \/ \d+ cacheable tasks)/) {
        $event = $1;
      } elsif (/$marker Suite "[^"]+" (started|$duration)$suffix/) {
        $event = "Suite (display name) $1";
      } elsif (/$marker (Suite|Test) (\w+)(?:\(([\w:]*)\))? ((?:with \d+ test cases? )?(?:started|$duration))$suffix/) {
        my ($kind, $base, $args, $status) = ($1, $2, $3, $4);
        my $name = $names{"$kind $base"} // "$kind (redacted)";
        $name .= length($args) ? "(...)" : "()" if defined $args;
        $event = "$name $status";
      }
      $event //= "other output" if $now - $last_output >= 1;
      if (defined $event) {
        printf $events "%.3f %s\n", $now, $event;
        $last_output = $now;
      }
    }
  ' "$timing_dir/$1.raw.log" "$report_dir/$1.log" "$1" "$timing_dir/identifiers"
}

run_timed() {
  if [ "$1" = build-for-testing ]; then
    set -- "$@" -showBuildTimingSummary
    if [ -z "${CI:-}" ]; then
      set -- "$@" -resultBundlePath "$timing_dir/build.xcresult"
    fi
  fi
  # Timestamp stderr independently and bypass xcbeautify for diagnostics.
  # Both pipelines finish before checking the filter or collecting artifacts.
  {
    NSUnbufferedIO=YES xcodebuild "$@" 2>&1 1>&3 3>&- | stamp_output "$1.stderr" >&2
  } 3>&1 | stamp_output "$1" | {
    if command -v xcbeautify >/dev/null 2>&1; then xcbeautify; else cat; fi
  }
}

# CI runs this in a separate step, even when the test shell could not exit cleanly.
collect_ci_gate_traces() {
  local state
  for state in "$1"/wn-timing.*/gate-start; do
    [ -f "$state" ] || continue
    collect_gate_traces "${state%/*}"
  done
}

# Resolve only for collection. Leave Xcode destination selection and boot order
# unchanged, and never read from a guessed device when names are ambiguous.
timing_simulator_id() {
  local destination="$1" id
  case "$destination" in
    *id=*) id="${destination##*id=}"; echo "${id%%,*}" ;;
    *name=*)
      xcrun simctl list devices available --json | jq -er --arg dest "$destination" '
        ($dest | split(",") | map(capture("^\\s*(?<key>\\w+)=(?<value>.+?)\\s*$")) | from_entries) as $d
        | [.devices | to_entries[]
           | select(.key | contains(".SimRuntime.iOS-"))
           | select($d.OS == null or $d.OS == "latest" or
                    (.key | endswith(".iOS-" + ($d.OS | gsub("\\."; "-")))))
           | .value[] | select(.isAvailable and .name == $d.name) | .udid]
        | if length == 1 then .[0] else empty end'
      ;;
    *) return 1 ;;
  esac
}

# The test host appends one record per completed case. A reused simulator can
# contain old launches, including earlier records for a reused PID.
collect_gate_traces() {
  local container destination udid timing_test_start report_dir="$1/report"
  read -r timing_test_start destination < "$1/gate-start" || return 1
  if ! udid=$(timing_simulator_id "$destination") || [ -z "$udid" ] ||
    ! container=$(xcrun simctl get_app_container "$udid" dev.ipf.whitenoise.ios.staging data) ||
    [ -z "$container" ]; then
    echo "warning: gate trace collection needs a unique simulator and Staging data container; try an id= destination" >&2
    return
  fi
  perl -MJSON::PP -e '
    use strict;
    use warnings;
    my ($dir, $start, @files) = @ARGV;
    my @rows;
    for my $file (@files) {
      next unless $file =~ m{/(gate-trace-\d+\.jsonl)$} && -f $file && !-l $file;
      my $name = $1;
      open my $in, "<", $file or next;
      my $out;
      while (my $line = <$in>) {
        my $row = eval { decode_json($line) };
        next unless ref($row) eq "HASH" && $row->{requested} && $row->{requested} >= $start;
        next unless defined $row->{test} && defined $row->{acquired} && defined $row->{released};
        if (!$out) {
          open $out, ">", "$dir/$name" or die "$name: $!";
        }
        print $out $line;
        push @rows, $row;
      }
    }
    if (!@rows) {
      warn "warning: no gate records found for this run\n";
      print "No completed gate records found for this run.\n";
      exit;
    }
    # A host can exit while holding a permit. Only completed holds are observable.
    my ($end, $covered, $gap) = (0, 0, 0);
    for my $r (sort { $a->{acquired} <=> $b->{acquired} } @rows) {
      if ($r->{acquired} > $end) {
        $gap = $r->{acquired} - $end if $end && $r->{acquired} - $end > $gap;
        $end = $r->{acquired};
      }
      if ($r->{released} > $end) {
        $covered += $r->{released} - $end;
        $end = $r->{released};
      }
    }
    printf "%d completed gated cases covering %.3fs. Largest gap between recorded holds: %.3fs.\n",
      scalar @rows, $covered, $gap;
    printf "%9s %9s  %s\n", "hold", "wait", "test";
    for my $r (sort { ($b->{released} - $b->{acquired}) <=> ($a->{released} - $a->{acquired}) } @rows) {
      printf "%9.3f %9.3f  %s\n", $r->{released} - $r->{acquired}, $r->{acquired} - $r->{requested}, $r->{test};
    }
  ' "$report_dir" "$timing_test_start" "$container"/tmp/gate-trace-*.jsonl > "$report_dir/gate-summary.txt"
}

finish_timing() {
  local status=$?
  set +e
  { kill "$probe_pid"; wait "$probe_pid"; } 2>/dev/null
  if [ -n "$boot_pid" ]; then
    { kill "$boot_pid"; wait "$boot_pid"; } 2>/dev/null
  fi
  timing_event "exit (status $status)"
  if [ "${GITHUB_ACTIONS:-}" != true ] && [ -f "$timing_dir/gate-start" ]; then
    collect_gate_traces "$timing_dir" || echo "warning: could not collect runtime gate timings" >&2
  fi
  exit "$status"
}
