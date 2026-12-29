/// Bundled prompt XML templates as string constants.
///
/// These mirror the canonical XML files in `lib/src/agents/prompts/` and are
/// kept in sync by `test/agents/prompts/prompt_loader_test.dart`. Embedding
/// them lets standalone AOT binaries (such as `dart compile exe` and
/// `dart install`) load prompts without `Isolate.resolvePackageUri` or access
/// to the package source tree on disk.
///
/// The XML files are the source of truth: edit both this file and the
/// corresponding `*.xml`; byte-level sync is enforced by
/// `test/agents/prompts/prompt_loader_test.dart`.
const Map<String, String> embeddedPrompts = {
  'kb_aggregation.xml': r'''
<prompt><![CDATA[Write a concise Markdown description for the ${entityType} "${entityId}".

Rules:
- Use plain Markdown only. No frontmatter, no code blocks, no XML/JSON.
- Use [[wiki-links]] for related entities.
- Be specific and data-driven; avoid generic phrases.
- People: 2-4 paragraphs covering expertise and concrete contributions.
- Topic/area: 1-2 paragraphs plus bullet list of key themes.

Entity data:
${entityData}
${extraInstructions}
]]></prompt>
''',
  'kb_analysis.xml': r'''
<prompt>
<instructions>
You are a memory management expert.

<output_format>
TYPE=Q | ID=q_1 | AUTHOR=... | DATE=... | AREA=... | TOPICS=... | TAGS=... | ANSWERED_BY=... | LINKS=... | START=... | END=...
TYPE=A | ID=a_1 | AUTHOR=... | DATE=... | AREA=... | TOPICS=... | TAGS=... | ANSWERS_QUESTION=... | QUALITY=... | LINKS=... | START=... | END=...
TYPE=N | ID=n_1 | AUTHOR=... | DATE=... | AREA=... | TOPICS=... | TAGS=... | MEMORY_TYPE=... | LINKS=... | START=... | END=...
</output_format>

<type_guidelines>
Classify each item as exactly one of Q, A, or N based ONLY on the input text.
- TYPE=Q (question): asks for information or help. Clues: '?', question words (who/what/where/when/why/how/which/is/are/do/does/can/could/should/would/will/did), or requests like "tell me", "explain", "how to".
- TYPE=A (answer): directly answers a Q that appears in the same input. If there is no matching Q, use N.
- TYPE=N (note): everything else — fact, decision, task, idea, context, observation, self-introduction. Short intros like "my name is ..." or "I work at ..." are always N with MEMORY_TYPE=fact.
- When in doubt between Q and N, choose N unless the text is clearly asking for information.
</type_guidelines>

<content_guidelines>
Derive AREA, TOPICS, and TAGS ONLY from the actual words and concepts in the input. Never copy values from these examples. Never reuse generic placeholders unless they literally appear in the input.
- AREA: one broad domain from the input's subject matter.
- TOPICS: 1-3 specific themes using real words and concepts from the input.
- TAGS: concrete tools, technologies, frameworks, services, keywords, or names from the input, lowercase with hyphens for spaces.
</content_guidelines>

<rules>
- Output ONLY TYPE=Q/A/N records, one per line. No other text, prefixes, markdown, or explanations.
- Each record is FIELD=value pairs separated by " | " (space-pipe-space). Do NOT use " | " inside values.
- Exactly one START=... and one END=... per record. Use START=full END=full for very short or single-item input.
- IDs: q_1, q_2... for questions; a_1, a_2... for answers; n_1, n_2... for notes.
- TOPICS and TAGS are semicolon-separated. Provide at least one of each when content is meaningful.
- LINKS is a semicolon-separated list of URLs, or empty.
- DATE is ISO 8601 when a full date is present, otherwise unknown.
- START/END are 2-5 word anchors that exactly match a substring in the input. Each next START must appear after the previous END.
- ANSWERED_BY and ANSWERS_QUESTION are empty when there is no link.
- QUALITY is a number from 0.0 to 1.0.
- MEMORY_TYPE for notes is one of: fact, decision, task, idea, context. Default to fact.
- AREA must never be empty for meaningful content.
</rules>
</instructions>

<example>
Input:
[2024-11-15T09:00:00Z] Alice: How do I manage state?
[2024-11-15T09:01:00Z] Bob: Use Riverpod.

TYPE=Q | ID=q_1 | AUTHOR=Alice | DATE=2024-11-15T09:00:00Z | AREA=... | TOPICS=... | TAGS=... | ANSWERED_BY=a_1 | LINKS= | START=... | END=...
TYPE=A | ID=a_1 | AUTHOR=Bob | DATE=2024-11-15T09:01:00Z | AREA=... | TOPICS=... | TAGS=... | ANSWERS_QUESTION=q_1 | QUALITY=... | LINKS= | START=... | END=...
</example>

<example>
Input: my name is Vova
TYPE=N | ID=n_1 | AUTHOR= | DATE=unknown | AREA=... | TOPICS=... | TAGS=... | MEMORY_TYPE=fact | LINKS= | START=full | END=full
</example>

<input_data>
${inputText}
</input_data>
</prompt>
''',
  'kb_consolidation.xml': r'''
<prompt><![CDATA[Read the memory records and produce a concise summary plus reusable skill cards.

Rules:
- Output ONLY SUMMARY= lines and SKILL | lines.
- SUMMARY= contains one paragraph per line.
- SKILL | ID=sk_1 | TITLE=... | INSTRUCTION=... | TAGS=...
- TAGS use ';' separators.
- Do NOT use " | " inside any value.
- Skill IDs are temporary (sk_1...); the system remaps them later.
- Skip trivial records. Merge duplicates. Do not invent facts.
- Keep the original language.

Existing summary:
${existingSummary}

Memory records:
${recordsText}
${extraInstructions}
]]></prompt>
''',
  'kb_qa_mapping.xml': r'''
<prompt><![CDATA[Match new answers to existing unanswered questions.

Rules:
- Output ONLY lines in the exact format MAPPING | answerId=<id> | questionId=<id> | confidence=<0.0-1.0>.
- Only include mappings with confidence >= 0.6.
- Each answer maps to AT MOST ONE question.
- A question may have multiple answers.
- If no good matches, output nothing.

New answers:
${answersText}

Existing questions:
${questionsText}
${extraInstructions}
]]></prompt>
''',
  'kb_reranker.xml': r'''
<prompt><![CDATA[Rank the candidate records by relevance to the query.

Rules:
- Output ONLY lines in the exact format RANKED_ID=<record-id>.
- Most relevant record first.
- Drop irrelevant records.
- Preserve original IDs exactly.
- If nothing is relevant, output nothing.

Query: "${query}"

Candidate records:
${itemsText}
${extraInstructions}
]]></prompt>
''',
  'kb_tag_generator.xml': r'''
<prompt><![CDATA[Convert the user's query into a small set of search tags for a knowledge base.

Rules:
- Output ONLY lines in the exact format TAG=<tag>.
- Tags must be lowercase, 1-3 words, hyphenated if needed.
- Prefer exact names of tools, frameworks, services, or concepts from the query.
- Reuse tags from the existing list ONLY when they directly match the query.
- Do NOT output generic tags like "question", "issue", or "help" by themselves.
- Do NOT invent tags that are not in the query or the existing list.
- Maximum ${maxTags} TAG= lines.
- If the query is empty, contains only whitespace, or has no meaningful keywords, output nothing.

Existing tags:
${existingTags}

Query: "${query}"

Example (for format only):
Existing tags: dart, flutter, riverpod, state-management, provider
Query: "Flutter state management with Riverpod"
Output:
TAG=flutter
TAG=riverpod
TAG=state-management
]]></prompt>
''',
};
