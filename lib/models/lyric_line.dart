class LyricLine {
  LyricLine({
    required this.text,
    this.timestampMs,
  });

  final String text;
  int? timestampMs;

  Map<String, dynamic> toJson() {
    return {
      'text': text,
      'timestampMs': timestampMs,
    };
  }

  factory LyricLine.fromJson(Map<String, dynamic> json) {
    return LyricLine(
      text: json['text'] as String? ?? '',
      timestampMs: json['timestampMs'] as int?,
    );
  }

  String formattedTime() {
    if (timestampMs == null) return '--:--.--';
    final totalCentiseconds = timestampMs! ~/ 10;
    final minutes = (totalCentiseconds ~/ 6000).toString().padLeft(2, '0');
    final seconds = ((totalCentiseconds % 6000) ~/ 100).toString().padLeft(2, '0');
    final centiseconds = (totalCentiseconds % 100).toString().padLeft(2, '0');
    return '$minutes:$seconds.$centiseconds';
  }
}