import 'package:flutter/material.dart';

/// Global NavigatorState key, used to access the root Navigator across widget lifecycles.
///
/// In some cases (e.g. exiting selection mode unmounts SelectionActionBar),
/// the passed-in widget context may become invalid. This key's currentContext
/// is then used as a fallback to show dialogs or navigate, avoiding reliance on an unmounted context.
final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();
