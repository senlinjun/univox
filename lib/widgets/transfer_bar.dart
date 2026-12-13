import 'package:flutter/material.dart';

import '../l10n/generated/app_localizations.dart';
import '../services/ft_service.dart';
import '../theme/graphite_query_tokens.dart';
import '../theme/graphite_query_widgets.dart';

/// Bottom transfer progress strip for the file manager screen: one compact
/// row while transferring (tap for details), finished history accessible via
/// the same sheet. Hidden entirely when there is nothing to show.
class TransferBar extends StatelessWidget {
  final VoidCallback onClearFinished;

  const TransferBar({super.key, required this.onClearFinished});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: FtTransferService.instance,
      builder: (context, _) {
        final jobs = FtTransferService.instance.jobs;
        if (jobs.isEmpty) {
          return const SafeArea(top: false, child: SizedBox.shrink());
        }
        final active = jobs.where((j) => j.isActive).toList();
        final headline = active.isNotEmpty ? active.last : jobs.last;

        final al = AppLocalizations.of(context);
        return Material(
          type: MaterialType.transparency,
          child: Container(
            decoration: const BoxDecoration(
              color: GraphiteColors.module,
              border: Border(
                top: BorderSide(color: GraphiteColors.hairline, width: 1),
              ),
            ),
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    InkWell(
                      onTap: () => _showDetailsSheet(context, al, jobs),
                      child: Row(
                        children: [
                          Icon(
                            headline.kind == TransferKind.upload
                                ? Icons.upload_outlined
                                : Icons.download_outlined,
                            size: 16,
                            color: GraphiteColors.secondary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              headline.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: GraphiteType.rowLabel(
                                color: GraphiteColors.ink,
                                fontSize: 13.5,
                              ),
                            ),
                          ),
                          Text(
                            '${(headline.progress * 100).toStringAsFixed(0)}%',
                            style: GraphiteType.monoIndex(
                              color: GraphiteColors.ink,
                            ),
                          ),
                          if (active.length > 1)
                            Padding(
                              padding: const EdgeInsets.only(left: 6),
                              child: Text(
                                '+${active.length - 1}',
                                style: GraphiteType.monoIndex(
                                  color: GraphiteColors.secondary,
                                ),
                              ),
                            ),
                          const SizedBox(width: 4),
                          const Icon(
                            Icons.keyboard_arrow_up,
                            size: 16,
                            color: GraphiteColors.secondary,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: GraphiteProgressLine(
                            value: headline.state == TransferState.active
                                ? (headline.progress > 0
                                      ? headline.progress
                                      : null)
                                : 1,
                            accent: headline.state == TransferState.active,
                          ),
                        ),
                        if (headline.isActive)
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(
                              minWidth: 32,
                              minHeight: 32,
                            ),
                            tooltip: al.fmCancelTransfer,
                            icon: const Icon(
                              Icons.close,
                              size: 16,
                              color: GraphiteColors.secondary,
                            ),
                            onPressed: () => FtTransferService.instance.cancel(
                              headline.taskId,
                            ),
                          )
                        else ...[
                          const SizedBox(width: 8),
                          GraphitePillButton.compact(
                            onPressed: () {
                              FtTransferService.instance.clearFinished();
                              onClearFinished();
                            },
                            icon: Icons.clear_all,
                            label: al.fmClearHistory,
                            variant: GraphitePillVariant.ghost,
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  void _showDetailsSheet(
    BuildContext context,
    AppLocalizations al,
    List<TransferJob> jobs,
  ) {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: GraphiteColors.module,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(
          top: Radius.circular(GraphiteRadii.module),
        ),
      ),
      builder: (ctx) => SafeArea(
        child: ListenableBuilder(
          listenable: FtTransferService.instance,
          builder: (context, _) {
            final current = FtTransferService.instance.jobs;
            return Material(
              type: MaterialType.transparency,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const GraphiteSheetHandle(),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        al.fmTransfersTitle,
                        style: GraphiteType.moduleHead(),
                      ),
                    ),
                  ),
                  const GraphiteHairline(),
                  if (current.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(20),
                      child: Text(
                        al.fmEmpty,
                        style: GraphiteType.body(
                          color: GraphiteColors.secondary,
                        ),
                      ),
                    )
                  else
                    Flexible(
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: current.length,
                        separatorBuilder: (_, __) => const GraphiteHairline(
                          margin: EdgeInsets.symmetric(horizontal: 20),
                        ),
                        itemBuilder: (context, index) {
                          final job = current[index];
                          return ListTile(
                            dense: true,
                            leading: Icon(
                              job.kind == TransferKind.upload
                                  ? Icons.upload_outlined
                                  : Icons.download_outlined,
                              size: 18,
                              color: GraphiteColors.secondary,
                            ),
                            title: Text(
                              job.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: GraphiteType.rowLabel(
                                color: GraphiteColors.ink,
                                fontSize: 14,
                              ),
                            ),
                            subtitle: Padding(
                              padding: const EdgeInsets.only(top: 6),
                              child: GraphiteProgressLine(
                                value: job.isActive
                                    ? (job.progress > 0 ? job.progress : null)
                                    : 1,
                                accent: job.isActive,
                              ),
                            ),
                            trailing: job.isActive
                                ? IconButton(
                                    visualDensity: VisualDensity.compact,
                                    icon: const Icon(
                                      Icons.close,
                                      size: 16,
                                      color: GraphiteColors.secondary,
                                    ),
                                    onPressed: () => FtTransferService.instance
                                        .cancel(job.taskId),
                                  )
                                : Text(
                                    _stateLabel(job, al),
                                    style: GraphiteType.meta(
                                      color: job.state == TransferState.done
                                          ? GraphiteColors.ink
                                          : GraphiteColors.secondary,
                                      fontSize: 12,
                                    ),
                                  ),
                          );
                        },
                      ),
                    ),
                  const SizedBox(height: 8),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  static String _stateLabel(TransferJob job, AppLocalizations al) {
    switch (job.state) {
      case TransferState.done:
        return al.fmStateDone;
      case TransferState.error:
        return al.fmStateError;
      case TransferState.canceled:
        return al.fmStateCanceled;
      case TransferState.active:
        return '';
    }
  }
}
