import QtQuick

// Local plain-text wrapper enforcing Text.PlainText on all plugin-owned text
// sinks so untrusted API strings can never be promoted to Qt rich text.
Text {
  textFormat: Text.PlainText
}
