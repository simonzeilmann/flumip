import 'package:material_ui/material_ui.dart';

import 'theme.dart';

/// A dialog body of a chosen width that still fits on a narrow window.
///
/// Every `AlertDialog` in the app sized its content with a bare
/// `SizedBox(width: …)` — 460, 460, 460, 520, 560. Those widths are fine
/// choices; the problem is that `SizedBox` is not a request, it is an
/// instruction. On a browser window narrower than the number, the child
/// overflows its dialog and Flutter paints the yellow-and-black stripe over it.
/// A 560px body needs a ~660px window, and nothing was stopping a narrower one.
///
/// The clamp keeps the chosen width whenever it fits and gives up exactly as
/// much as it must otherwise. The room kept back is the theme's dialog inset on
/// both sides ([kDialogInset], 16px each since phones got wider dialogs) plus
/// 16px; it was a fixed 96 when the inset was Material's 40.
class DialogBody extends StatelessWidget {
  const DialogBody({super.key, required this.width, required this.child});

  /// The width to use when the window allows it.
  final double width;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    // The theme's inset on both sides, plus the 16 this always kept in hand.
    final available =
        MediaQuery.sizeOf(context).width - kDialogInset.horizontal - 16;
    return SizedBox(
      // `MediaQuery` is right here and wrong in ResponsiveRow: a dialog floats
      // above the layout and is bounded by the window itself, not by whatever
      // constrains the widget that opened it.
      width: width < available ? width : available,
      child: child,
    );
  }
}
