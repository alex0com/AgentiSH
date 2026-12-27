import Foundation

/// A rough token count for a request, to decide when to shorten the context before sending it.
/// About 3.5 bytes per token for English and code, plus a little per message for the template.
public enum ContextEstimate {
    public static func tokens(messages: [ChatMessage], tools: [ToolDefinition]) -> Int {
        var bytes = 0
        var images = 0
        for message in messages {
            bytes += 16
            for part in message.content {
                switch part {
                case .text(let text): bytes += text.utf8.count
                case .image: images += 1
                }
            }
            bytes += message.reasoning?.utf8.count ?? 0
            for call in message.toolCalls { bytes += call.name.utf8.count + call.arguments.utf8.count + 16 }
        }
        for tool in tools { bytes += tool.openAIJSON.encodedString().utf8.count }
        return Int((Double(bytes) / 3.5).rounded(.up)) + images * 800
    }
}
