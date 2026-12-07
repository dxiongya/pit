import Foundation

/// Hook for AI-powered enrichment (the second half of phase one, implemented elsewhere).
///
/// Called once per item **after** rule-based paste processing has finished and the
/// item is `done` (or `failed`-degraded to `done`). A real implementation should:
///   1. Set `status = .enriching` while working.
///   2. Run the `understand` feature: generate `title` (≤12 words), `summary` (≤2
///      sentences) and 2–4 `tags` (via `ItemStore.setTags(_:for:source: .ai)`);
///      images go to a model with the IMG capability flag, skipped if none exists.
///   3. Run the `classify` feature: pick one collection among those whose
///      `allowed_type` matches the item type (`nil` → leave/move to Inbox).
///   4. Set `status = .done` (or `.failed` on unrecoverable error).
/// If no provider is configured, the whole step is skipped (this no-op).
protocol AIEnrichmentService: Sendable {
    func enrich(itemID: String) async
}

/// Placeholder used until providers/Settings are implemented.
struct NoOpAIEnrichmentService: AIEnrichmentService {
    func enrich(itemID: String) async {}
}
