// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use
import 'dart:html' as html;
import 'package:flutter/widgets.dart';

Widget buildPdfFrame(Uri uri) => HtmlElementView.fromTagName(
      tagName: 'iframe',
      onElementCreated: (element) => (element as html.IFrameElement)
        ..src = uri.toString()
        ..style.border = 'none',
    );
