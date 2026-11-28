---
name: mem
description: Answers a question from the basic-memory `notebook` vault, or stores information there as a note and commits it. `/mem <question>` to recall, `/mem save <information>` to store.
argument-hint: "<question> | save <information>"
disable-model-invocation: true
---

# mem

`/mem` reaches the user's knowledge base: the basic-memory project `notebook`, a Markdown vault at `~/sources/notebook` that is also an Obsidian vault and a git repo. The `.md` files are the source of truth; basic-memory indexes them for search. Each folder's `index.md` and `log.md` are generated navigation, not notes: never a source to cite or a place to write, even when they top the search results.

Request: $ARGUMENTS

## Setup

- The basic-memory tools are usually deferred. Load them before the first call with the `ToolSearch` query `select:mcp__basic-memory__bm_search,mcp__basic-memory__bm_read,mcp__basic-memory__bm_context,mcp__basic-memory__bm_write,mcp__basic-memory__bm_edit,mcp__basic-memory__bm_project`.
- Pass `project="notebook"` on every call.
- If the MCP server is not connected, call the same tools through the CLI, `bm tool <search|read|context|write|edit> --project notebook` (`--help` on each), and say so in the reply.
- Vault content stays on this machine. It holds employer records, so keep it out of web searches and other external services.

## Pick the mode

- **Store** when the request tells you to keep something: "save …", "store …", "remember that …", "note down …", "add … to my notes".
- **Recall** for everything else: a question, a topic, a name. A question stays Recall even when it uses those words ("do you remember my bike fit numbers?").
- A request that both asks and gives something to keep runs Recall, then Store.
- An empty request: show `bm_project(command="recent", project="notebook")` and ask what to find or store.

When a request could be either, Recall: it changes nothing, and you can offer to save afterwards.

## Recall

1. **Search.** `bm_search(query=..., project="notebook")` ranks hybrid (keyword plus semantic) by default, so it nearly always returns hits; each is a candidate, not an answer. When the question is about one area, scope it with `path` to that folder; the folder map is in the `vault-guide` note. When no candidate answers, run at least three distinct searches before concluding the notes are silent: rephrase with synonyms, use `mode="text"` for exact strings (identifiers, error messages, names) and `mode="title"` for a note known by name, and drop the `path` scope.
2. **Read.** Open each candidate with `bm_read`; `section` or `max_tokens` keep long notes bounded. A hit counts only when its content answers the question. When the answer spans linked notes, open the notes it links to. `bm_context(..., since="365d")` lists them in one call, but only those changed within the last year; its default window is 7 days.
3. **Answer.** Lead with the answer and cite each note by its path, `~/sources/notebook/<path>`. Label anything added from general knowledge as such. Where notes disagree, show both, with the date each one states, if any.

Done when every claim in the answer traces to a note whose content you read with `bm_read`, or is labeled general knowledge.

If no note answers, say so plainly, list the queries tried, and offer three ways on: answer from general knowledge, store the answer, or search `archive/`. The archive holds superseded and sensitive material and is unindexed on purpose, so `bm_search` never sees it. Search it only when the user asks, with `rg -i "<terms>" ~/sources/notebook/archive`, and flag what it finds as superseded.

## Store

The user asked to store, so write without asking for approval. Ask first only when two existing notes could own the content, or when the write would replace or contradict text already in a note; then show the old and new text and let the user choose.

1. **Capture.** Write a _standalone_ note: someone reading it in a year, without this conversation, should understand it. When the request points at the conversation ("save this", "store the plan above"), the source is that material, condensed. Keep the source's facts and wording, add nothing that is not in it, and turn relative dates ("yesterday", "next sprint") into absolute ones.
   Credentials (passwords, API keys, tokens, private keys) stay out of the vault, because it is a git repo; tell the user and suggest their password manager. Recording where a credential lives is fine.
2. **Find the home.** Search for a note that already covers the topic, as in Recall steps 1 and 2.
   - A note already owns it: `bm_read(..., output_format="json")` returns its content and checksum. Add the material at the end of the section it belongs in, with `bm_edit` and `expected_checksum`: `insert_before_section` on the following heading, or `append` when it belongs in the last section. A note ending in a body `Tags:` line keeps that line last; insert above it with `find_replace`.
   - No note does: first read the placement and naming rules, the `vault-guide` note and the `Invariants that are easy to break` section of `AGENTS.md`, both with `bm_read`. New notes go under `projects/`, `areas/` or `resources/`; `archive/` is outside the index. Then `bm_write(title=..., directory=..., content=..., tags=[...], project="notebook")`; it generates the frontmatter and the permalink.
3. **Shape.** Use prose or headings for context, each discrete fact as an observation, and each link to an existing note as a relation. basic-memory indexes both, and observations are searchable by category:

   ```markdown
   - [decision] Use franz-go instead of sarama for the ingest service #kafka
   - [caveat] Rebalances pause partitions for up to session.timeout.ms
   - relates_to [[Kafka consumer groups]]
   ```

4. **Verify.** `bm_read` the note and confirm it holds what you meant to store.
5. **Rebuild and commit.** The user has authorized this skill to commit every write without asking, on whatever branch the vault has checked out. Create or switch no branches, and never push. Run the block as one command, escaping any `"`, `$` or backtick in the note path:

   ```bash
   vault=~/sources/notebook
   note="<path of the note, relative to the vault>"
   bm wiki rebuild --project notebook &&
   git -C "$vault" add -- ":(literal)$note" index.md log.md '*/index.md' '*/log.md' &&
   git -C "$vault" commit -m "notes: <add|update> <lowercase summary>" -- ":(literal)$note" index.md log.md '*/index.md' '*/log.md' &&
   git -C "$vault" show --stat --format=%h HEAD
   ```

   The chain stops at the first failure. Then report that output and `git -C "$vault" status --short`, and leave the working tree as it is; a rebuild that reports `database is locked` can simply be rerun.
   Expect the commit to include most of the vault's `index.md` and `log.md` files, because each rebuild restamps them. The pathspecs keep everything else out, so other uncommitted or staged work stays as it was. If `git status --short` shows other uncommitted notes, say so: the rebuilt navigation lists them although this commit leaves them out.

Done when `bm_read` returns the intended content and `HEAD` holds the note plus regenerated navigation files, nothing else.

Then report the note's path, whether it was created or extended, a one-line summary of what was saved, and the commit hash.
