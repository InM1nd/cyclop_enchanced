import Foundation

/// Counts agent processes on another machine (Linux) over SSH, so agents
/// that a Tandem/T3 setup offloads to a desktop still show up here.
public enum RemoteAgentScan {
    /// POSIX sh fed to `ssh host sh -s`. Same rules as the local scan:
    /// Gemini CLI under Node is told apart by its script, and a codex process
    /// counts the `rollout-*.jsonl` threads it holds open, at least once.
    public static let script = #"""
    c=0; x=0; u=0; o=0; g=0
    for d in /proc/[0-9]*; do
      n=$(cat "$d/comm" 2>/dev/null) || continue
      case $n in
        claude) c=$((c+1)) ;;
        codex) k=$(ls -l "$d/fd" 2>/dev/null | grep -c 'rollout-.*\.jsonl'); [ "$k" -gt 0 ] || k=1; x=$((x+k)) ;;
        cursor-agent) u=$((u+1)) ;;
        opencode) o=$((o+1)) ;;
        gemini|antigravity) g=$((g+1)) ;;
        node*) a=$(tr '\0' '\n' < "$d/cmdline" 2>/dev/null | sed -n 2p)
          case $a in gemini|*/gemini|*/@google/gemini-cli/*/gemini.js) g=$((g+1)) ;; esac ;;
      esac
    done
    echo "agents claude=$c codex=$x cursor=$u opencode=$o gemini=$g"
    """#

    /// Parses the script's last line; nil when it never got that far.
    public static func parse(_ output: String) -> [String: Int]? {
        guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix("agents ") }) else { return nil }
        var counts: [String: Int] = [:]
        for pair in line.dropFirst("agents ".count).split(separator: " ") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, let value = Int(parts[1]) else { return nil }
            counts[String(parts[0])] = value
        }
        return counts
    }

    /// Host aliases from the setting: commas or whitespace between them.
    public static func hosts(in setting: String) -> [String] {
        setting.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }
}
