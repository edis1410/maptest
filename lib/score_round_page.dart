import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import 'main.dart';
import 'powersync/database.dart';

const _uuid = Uuid();

/// Lets the user log throws per hole and persist a round into the local
/// PowerSync DB. The write is queued offline-first; the connector flushes it
/// to Supabase when network is available.
class ScoreRoundPage extends StatefulWidget {
  const ScoreRoundPage({super.key, required this.course, required this.holes});

  final MapMarker course;
  final int holes;

  @override
  State<ScoreRoundPage> createState() => _ScoreRoundPageState();
}

class _ScoreRoundPageState extends State<ScoreRoundPage> {
  late final Map<int, int> _throwsByHole = {
    for (var i = 1; i <= widget.holes; i++) i: 3,
  };
  bool _saving = false;

  int get _totalThrows =>
      _throwsByHole.values.fold<int>(0, (sum, value) => sum + value);

  void _adjust(int hole, int delta) {
    setState(() {
      final next = (_throwsByHole[hole] ?? 0) + delta;
      _throwsByHole[hole] = next.clamp(1, 20);
    });
  }

  Future<void> _saveRound() async {
    if (_saving) return;

    final ownerId = Supabase.instance.client.auth.currentUser?.id;
    if (ownerId == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Cannot save round: not signed in to Supabase yet.'),
        ),
      );
      return;
    }

    setState(() => _saving = true);

    final nowIso = DateTime.now().toUtc().toIso8601String();
    final roundId = _uuid.v4();

    try {
      await db.writeTransaction((tx) async {
        await tx.execute(
          'INSERT INTO rounds(id, owner_id, course_id, course_name, played_at, total_throws, created_at) '
          'VALUES (?, ?, ?, ?, ?, ?, ?)',
          [
            roundId,
            ownerId,
            widget.course.id,
            widget.course.name,
            nowIso,
            _totalThrows,
            nowIso,
          ],
        );

        for (final entry in _throwsByHole.entries) {
          await tx.execute(
            'INSERT INTO scores(id, owner_id, round_id, hole_number, throws, created_at) '
            'VALUES (?, ?, ?, ?, ?, ?)',
            [_uuid.v4(), ownerId, roundId, entry.key, entry.value, nowIso],
          );
        }
      });

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Round saved · $_totalThrows throws'),
          duration: const Duration(seconds: 2),
        ),
      );
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to save round: $e')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF6F7F8),
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        foregroundColor: const Color(0xFF222222),
        title: Text(
          widget.course.name,
          style: const TextStyle(fontWeight: FontWeight.w800),
        ),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
                itemCount: widget.holes,
                separatorBuilder: (context, index) =>
                    const SizedBox(height: 10),
                itemBuilder: (context, index) {
                  final hole = index + 1;
                  final throws = _throwsByHole[hole] ?? 3;
                  return _HoleRow(
                    hole: hole,
                    throws: throws,
                    onMinus: () => _adjust(hole, -1),
                    onPlus: () => _adjust(hole, 1),
                  );
                },
              ),
            ),
            Container(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
              decoration: const BoxDecoration(
                color: Colors.white,
                boxShadow: [
                  BoxShadow(
                    color: Color(0x14000000),
                    blurRadius: 16,
                    offset: Offset(0, -4),
                  ),
                ],
              ),
              child: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'Total throws',
                        style: TextStyle(
                          color: Color(0xFF8A8A8A),
                          fontSize: 14,
                        ),
                      ),
                      Text(
                        '$_totalThrows',
                        style: const TextStyle(
                          color: Color(0xFF222222),
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    height: 56,
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: Colors.black,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                      onPressed: _saving ? null : _saveRound,
                      child: _saving
                          ? const SizedBox(
                              height: 20,
                              width: 20,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Text(
                              'Save round',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HoleRow extends StatelessWidget {
  const _HoleRow({
    required this.hole,
    required this.throws,
    required this.onMinus,
    required this.onPlus,
  });

  final int hole;
  final int throws;
  final VoidCallback onMinus;
  final VoidCallback onPlus;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            alignment: Alignment.center,
            decoration: const BoxDecoration(
              color: Color(0xFFEAF6EF),
              shape: BoxShape.circle,
            ),
            child: Text(
              '$hole',
              style: const TextStyle(
                color: Color(0xFF20B26B),
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          const SizedBox(width: 14),
          const Expanded(
            child: Text(
              'Hole',
              style: TextStyle(
                color: Color(0xFF222222),
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          _StepperButton(icon: Icons.remove, onPressed: onMinus),
          const SizedBox(width: 12),
          SizedBox(
            width: 28,
            child: Text(
              '$throws',
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Color(0xFF222222),
                fontSize: 18,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          const SizedBox(width: 12),
          _StepperButton(icon: Icons.add, onPressed: onPlus),
        ],
      ),
    );
  }
}

class _StepperButton extends StatelessWidget {
  const _StepperButton({required this.icon, required this.onPressed});

  final IconData icon;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFFF4F5F6),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onPressed,
        child: SizedBox(
          width: 36,
          height: 36,
          child: Icon(icon, size: 18, color: const Color(0xFF222222)),
        ),
      ),
    );
  }
}
