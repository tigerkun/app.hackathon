enum ReportStatus { pending, approved, rejected }

class Report {
  final String id;
  final String type;

  /// M-detail: honest incident heading (5-120 chars) — required for new
  /// reports; null for legacy local reports created before this existed.
  final String? title;
  final String location;
  final String description;
  final DateTime time;
  final String? photoUrl;
  ReportStatus status;

  Report({
    required this.id,
    required this.type,
    this.title,
    required this.location,
    required this.description,
    required this.time,
    this.photoUrl,
    this.status = ReportStatus.pending,
  });
}
