"""Coding-Agent fuer Issues/PRs (aufgerufen von .github/workflows/ai-agent.yml).

Liest das GitHub-Ereignis (Label am Issue oder Kommentar), baut daraus den Auftrag und laesst den
Claude Agent SDK im ausgecheckten Repo arbeiten. Modelle kommen aus der Umgebung:
  - AGENT_MODEL     Hauptagent (plant, verteilt, fuehrt zusammen), z. B. claude-fable-5-2
  - SUBAGENT_MODEL       Modell der parallelen "worker"-Subagenten (anspruchsvolle Teilaufgaben)
  - FAST_SUBAGENT_MODEL  optional: Modell der "worker-fast"-Subagenten (einfache Teilaufgaben)
  - SUBAGENT_EFFORT, FAST_SUBAGENT_EFFORT  optional: Denkstufe der Worker (z. B. max fuer DeepSeek);
                         leer = Standard der CLI
  - Mistral-Varianten laufen ueber ANTHROPIC_BASE_URL (lokaler LiteLLM-Proxy)
Committen, Pushen und Kommentieren uebernimmt der Workflow, nicht der Agent.
Ergebnis: $RUNNER_TEMP/agent_result.md (Zusammenfassung) und agent_status (success|partial|error).
"""

import asyncio
import json
import os
import sys

from claude_agent_sdk import (
    AgentDefinition,
    AssistantMessage,
    ClaudeAgentOptions,
    ResultMessage,
    TextBlock,
    ToolUseBlock,
    query,
)


def build_prompt(event: dict) -> str:
    issue = event["issue"]
    comment = event.get("comment")
    is_pr = bool(issue.get("pull_request"))
    art = "Pull Request" if is_pr else "Issue"
    base = event["repository"].get("default_branch", "main")
    pr_hint = (
        f"- Der Branch dieses Pull Requests ist ausgecheckt. Die bisherigen Aenderungen siehst du mit "
        f"`git diff origin/{base}...HEAD`.\n"
        if is_pr
        else "- Ein neuer Branch fuer dieses Issue ist ausgecheckt.\n"
    )
    if comment:
        trigger = f"Kommentar von @{comment['user']['login']}, der dich aufgerufen hat:\n{comment['body']}"
    elif event.get("label"):
        who = (event.get("sender") or {}).get("login", "?")
        trigger = (f"@{who} hat das Label \"{event['label']['name']}\" gesetzt und dich damit beauftragt; "
                   "der Auftrag steht in Titel und Beschreibung oben.")
    else:
        trigger = f"Das Issue wurde von @{issue['user']['login']} eroeffnet; der Auftrag steht in Titel und Beschreibung oben."
    return f"""Du arbeitest als Coding-Agent im Repository {os.environ.get('GITHUB_REPOSITORY', '')}.
Das Arbeitsverzeichnis ist der Checkout des Repositorys.

Auftrag aus {art} #{issue['number']}: "{issue['title']}"

Beschreibung des {art}s:
{issue.get('body') or '(keine Beschreibung)'}

{trigger}

Vorgehen:
{pr_hint}- Halte dich an CLAUDE.md bzw. AGENTS.md im Repository.
- Setze den Auftrag mit moeglichst kleinen, sauberen Aenderungen im Stil des Repos um.
- Baue und teste mit den Befehlen aus CLAUDE.md und behebe Fehler, bis alles gruen ist,
  soweit das in dieser Umgebung moeglich ist (keine Hardware, kein Flashen).
- Ist der Auftrag unklar, aendere nichts und formuliere stattdessen deine Rueckfragen.
- Fuehre KEINE git-Befehle aus, die committen, pushen, Branches wechseln oder die Historie aendern
  (kein git commit/push/checkout/reset/rebase). Das macht der Workflow. Aendere nichts unter .github/.
- Teilaufgaben parallel: Besteht der Auftrag aus mehreren voneinander unabhaengigen Teilaufgaben
  (verschiedene Dateien/Module, Recherche neben Umsetzung), dann plane zuerst und starte dafuer mehrere
  Subagenten GLEICHZEITIG, also mehrere Agent-Aufrufe in EINER Antwort: `worker` fuer anspruchsvolle
  Umsetzung, `worker-fast` (falls vorhanden) fuer einfache oder mechanische Teile. Gib jedem Worker einen
  vollstaendigen, eigenstaendigen Auftrag: Ziel, betroffene Dateien, Schnittstellen zu den anderen Teilen,
  Build-/Testbefehl und was er zurueckmelden soll. Zwei Worker duerfen nie dieselbe Datei aendern.
  Du fuehrst die Ergebnisse zusammen und baust und testest am Ende selbst das Ganze.
  Kleine oder eng verzahnte Auftraege erledigst du direkt, ohne Subagenten.
- Arbeite zielgerichtet: Du hast nur eine begrenzte Zahl an Schritten. Ist der Auftrag zu gross,
  setze einen sinnvollen, lauffaehigen Teil um und beschreibe den Rest als naechste Schritte.
- Gib keine Zugangsdaten oder Umgebungsvariablen aus.

Antworte zum Schluss mit einer kurzen Zusammenfassung auf Deutsch (Markdown):
was du geaendert hast, das Build-/Testergebnis und was ein Mensch noch pruefen muss.
"""


async def run() -> int:
    event_path = os.environ.get("AGENT_EVENT_PATH") or os.environ["GITHUB_EVENT_PATH"]
    with open(event_path, encoding="utf-8") as f:
        event = json.load(f)

    worker = AgentDefinition(
        description=(
            "Setzt eine klar abgegrenzte Teilaufgabe eigenstaendig um (Code lesen/schreiben/aendern, bauen, "
            "testen, recherchieren). Fuer unabhaengige Teilaufgaben mehrere Worker parallel starten."
        ),
        prompt=(
            "Du bist ein Worker eines Coding-Agenten und arbeitest im Checkout des Repositorys. "
            "Lies zuerst CLAUDE.md bzw. AGENTS.md und halte dich daran. Erledige genau die beschriebene "
            "Teilaufgabe und aendere nur die Dateien, die dazu gehoeren; andere Worker arbeiten gleichzeitig "
            "an anderen Dateien. Keine git-Befehle, die committen, pushen, Branches wechseln oder die Historie "
            "aendern. Nichts unter .github/ aendern. Keine Zugangsdaten oder Umgebungsvariablen ausgeben. "
            "Melde am Ende kurz auf Deutsch zurueck: was du geaendert hast (Dateien), Build-/Testergebnis, "
            "offene Punkte."
        ),
        tools=["Read", "Edit", "Write", "Glob", "Grep", "Bash"],
        model=os.environ.get("SUBAGENT_MODEL") or "inherit",
        maxTurns=int(os.environ.get("SUBAGENT_MAX_TURNS", "200")),
        effort=os.environ.get("SUBAGENT_EFFORT") or None,
    )
    agents = {"worker": worker}
    fast_model = os.environ.get("FAST_SUBAGENT_MODEL")
    if fast_model:
        agents["worker-fast"] = AgentDefinition(
            description=(
                "Schneller, guenstiger Worker fuer einfache, klar umrissene Teilaufgaben: Dateien suchen und "
                "lesen, Recherche, Boilerplate, mechanische oder kleine Aenderungen, einzelne Befehle ausfuehren. "
                "Fuer anspruchsvolle Umsetzung oder Fehlersuche stattdessen `worker` nehmen."
            ),
            prompt=worker.prompt,
            tools=worker.tools,
            model=fast_model,
            maxTurns=int(os.environ.get("SUBAGENT_MAX_TURNS", "200")),
            effort=os.environ.get("FAST_SUBAGENT_EFFORT") or None,
        )
    options = ClaudeAgentOptions(
        # "Agent" (frueher "Task") erlaubt dem Hauptagenten, Subagenten zu starten.
        allowed_tools=["Read", "Edit", "Write", "Glob", "Grep", "Bash", "Agent", "Task"],
        agents=agents,
        permission_mode="acceptEdits",
        setting_sources=["project"],
        max_turns=int(os.environ.get("MAX_TURNS", "40")),
        model=os.environ.get("AGENT_MODEL") or None,
        cwd=os.getcwd(),
    )

    last_text = ""
    result = None
    error = None
    subagents = 0
    models = set()
    try:
        async for msg in query(prompt=build_prompt(event), options=options):
            if isinstance(msg, AssistantMessage):
                is_sub = bool(getattr(msg, "parent_tool_use_id", None))
                if getattr(msg, "model", None):
                    models.add(msg.model)
                for block in msg.content:
                    if isinstance(block, TextBlock) and block.text.strip():
                        if is_sub:
                            print("  [worker] " + block.text.replace("\n", "\n  [worker] "), flush=True)
                        else:
                            last_text = block.text
                            print(block.text, flush=True)
                    elif isinstance(block, ToolUseBlock):
                        if block.name in ("Agent", "Task"):
                            subagents += 1
                            desc = block.input.get("description") or str(block.input.get("prompt", ""))[:120]
                            print(f"[Subagent {subagents}] {block.input.get('subagent_type', '?')}: {desc}", flush=True)
                        else:
                            prefix = "  [worker] " if is_sub else ""
                            print(f"{prefix}[Tool] {block.name}: {json.dumps(block.input, ensure_ascii=False)[:300]}", flush=True)
            elif isinstance(msg, ResultMessage):
                result = msg
    except Exception as exc:  # z. B. Schrittlimit erreicht oder API-Fehler
        error = str(exc)
        print(f"[Fehler] {error}", flush=True)

    is_error = bool(error or result is None or result.is_error)
    summary = (result.result if result and result.result else last_text) or "(keine Zusammenfassung)"
    if error and "maximum number of turns" in error:
        summary = ("**Schrittlimit erreicht** – der Agent wurde vor dem Abschluss gestoppt. "
                   "Bisherige Aenderungen sind als Entwurfs-PR gesichert; zum Weitermachen im PR "
                   "denselben Agenten per Kommentar (z. B. `@claude` oder `@mistral`) mit dem naechsten Teilschritt beauftragen.\n\n"
                   "Letzte Meldung des Agenten:\n\n" + (last_text or "(keine)"))
    elif error:
        summary = f"**Fehler:** `{error[:500]}`\n\nLetzte Meldung des Agenten:\n\n" + (last_text or "(keine)")
    cost = getattr(result, "total_cost_usd", None) if result else None
    turns = getattr(result, "num_turns", None) if result else None

    status = "success" if not is_error else ("partial" if error and "maximum number of turns" in error else "error")
    with open(os.path.join(os.environ.get("RUNNER_TEMP", "."), "agent_status"), "w", encoding="utf-8") as f:
        f.write(status)

    if result and getattr(result, "model_usage", None):
        models.update(result.model_usage.keys())
    via_proxy = bool(os.environ.get("ANTHROPIC_BASE_URL"))

    footer = []
    if turns is not None:
        footer.append(f"{turns} Schritte")
    if subagents:
        footer.append(f"{subagents} Subagenten")
    if models and not via_proxy:
        footer.append("Modelle: " + ", ".join(sorted(models)))
    # Kostenangabe nur fuer Claude; bei Mistral rechnet Claude Code mit Anthropic-Preisen (falsch).
    if cost and not via_proxy:
        footer.append(f"ca. {cost:.2f} $")
    with open(os.path.join(os.environ.get("RUNNER_TEMP", "."), "agent_result.md"), "w", encoding="utf-8") as f:
        f.write(summary.strip() + "\n")
        if footer:
            f.write("\n<sub>" + " · ".join(footer) + "</sub>\n")

    print(json.dumps({"status": status, "turns": turns, "cost": cost, "subagents": subagents,
                      "models": sorted(models)}), flush=True)
    return 1 if is_error else 0


if __name__ == "__main__":
    sys.exit(asyncio.run(run()))
