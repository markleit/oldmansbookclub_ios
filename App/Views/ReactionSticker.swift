import SwiftUI

/// #264 — "I mean guy!", the club's own reaction. It's stored as its words, like any emoji is, so the
/// server needs to know nothing about it and app versions before 2.4 show the words themselves.
/// Changing the text would orphan the reactions already on messages.
enum ReactionSticker {
    static let iMeanGuy = "I mean guy!"

    static func isSticker(_ reaction: String) -> Bool { reaction == iMeanGuy }
}

/// A reaction as it's drawn everywhere: the sticker as a sticker, anything else as its emoji.
struct ReactionGlyph: View {
    let reaction: String
    /// Point size of an emoji here; the sticker is drawn to sit well beside one.
    let size: CGFloat

    var body: some View {
        if ReactionSticker.isSticker(reaction) {
            StickerBadge(words: reaction, size: size * 0.8)
        } else {
            Text(reaction).font(.system(size: size))
        }
    }
}

/// Heavy comic lettering on a tilted orange badge with a white die-cut edge.
private struct StickerBadge: View {
    let words: String
    let size: CGFloat

    var body: some View {
        Text(words.uppercased())
            .font(.system(size: size, weight: .black, design: .rounded))
            .italic()
            .lineLimit(1)
            .fixedSize()
            .foregroundColor(.white)
            .shadow(color: .black.opacity(0.35), radius: 0, x: size * 0.06, y: size * 0.06)
            .padding(.horizontal, size * 0.55)
            .padding(.vertical, size * 0.22)
            .background(
                RoundedRectangle(cornerRadius: size * 0.5, style: .continuous)
                    .fill(LinearGradient(colors: [Color(red: 1.0, green: 0.55, blue: 0.10), Color(red: 0.88, green: 0.25, blue: 0.10)],
                                         startPoint: .top, endPoint: .bottom))
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.5, style: .continuous)
                    .strokeBorder(Color.white, lineWidth: max(1, size * 0.1))
            )
            .shadow(color: .black.opacity(0.2), radius: size * 0.08, y: size * 0.06)
            .rotationEffect(.degrees(-3))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(words)
    }
}

/// Puts the reactions over a bubble's outer top corner, at their full width (an overlay squeezes them
/// to the bubble's, which cut the count off a sticker on "OK").
struct ReactionPlacement: Layout {
    /// Your own messages have theirs on the left.
    let onLeft: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        for subview in subviews {
            let spot = Self.spot(reactions: subview.sizeThatFits(.unspecified).width, bubble: bounds.width, onLeft: onLeft)
            subview.place(at: CGPoint(x: bounds.minX + spot.x, y: bounds.minY + spot.y), proposal: .unspecified)
        }
    }

    /// Where the reactions' top left corner goes, from the bubble's.
    static func spot(reactions: CGFloat, bubble: CGFloat, onLeft: Bool) -> CGPoint {
        // A sticker, or several reactions. An emoji and its count is about 45.
        let wide = reactions > 70
        // Over a short bubble a wide one would also cover the name above it: hang it off the side.
        if wide, bubble < reactions + 60 {
            return CGPoint(x: onLeft ? 14 - reactions : bubble - 14, y: -10)
        }
        // Over a longer one it reaches the words, so it sits a little higher than an emoji does.
        return CGPoint(x: onLeft ? -6 : bubble - reactions + 6, y: wide ? -17 : -12)
    }
}
