# How Rede chooses meeting highlights

The compact build stores speech recognition weights separately from the application. It can select up to three original sentences from a German transcript even when Apple Intelligence and Qwen are both unavailable. This preserves the speaker and timestamp for each selected line. It does not resolve contradictions between different parts of a meeting. Always check the transcript before sending notes.

## Small local comparison

Eight synthetic German sales conversations with six short statements each were annotated with three important statements per conversation. We compared the deterministic selection in `MeetingHighlights` with the same sentence-ID selection instruction sent to two local quantized Qwen models. No client audio or real transcripts were used.

| Method | Target sentences selected / 24 | Sentences shown | Empty results / 8 |
| --- | ---: | ---: | ---: |
| Rules | 20 | 21 | 0 |
| Qwen 2.5 1.5B Q4_K_M | 17 | 24 | 0 |
| Qwen 2.5 0.5B Q4_K_M | 8 | 20 | 1 |

This is a development smoke test, not an independent benchmark. The examples were written for this app and favor explicit dates, amounts and commitments. This does not measure accuracy on long or noisy calls, the quality of free-form summaries, speaker separation or transcription accuracy.

The rules are in `Sources/VocaMac/Services/MeetingHighlights.swift`. The optional local selector and its prompt are in `Sources/VocaMac/Services/MeetingLocalNotes.swift`. If the model returns invalid sentence IDs, Rede falls back to source quotations.
