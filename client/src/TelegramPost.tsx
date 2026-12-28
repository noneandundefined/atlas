import type { ReactNode } from 'react'
import { Quote } from 'lucide-react'

export type PostEntity = {
    type: 'bold' | 'italic' | 'underline' | 'blockquote'
    offset: number
    length: number
}

function order(a: PostEntity, b: PostEntity) {
    return (
        a.offset - b.offset ||
        b.length - a.length ||
        Number(b.type === 'blockquote') - Number(a.type === 'blockquote')
    )
}

// Telegram offsets and textarea positions both count UTF-16 code units.
// Prefer the caret to disambiguate edits inside a run of identical characters.
export function editEntities(before: string, entities: PostEntity[], after: string, caret: number) {
    if (!entities.length || before === after) return entities
    const delta = after.length - before.length
    let end = caret - delta
    if (end < 0 || before.slice(end) !== after.slice(caret)) end = before.length
    let start = 0
    while (start < end && start < end + delta && before[start] === after[start]) start++
    while (end > start && end + delta > start && before[end - 1] === after[end + delta - 1]) end--
    // Two different emoji may share half a surrogate pair.
    if (/[\uDC00-\uDFFF]/.test(before[start])) start--
    if (/[\uDC00-\uDFFF]/.test(before[end])) end++

    // Typing on either edge of a quote extends it to the line boundary.
    // Move any inline spans sharing that edge together to preserve nesting.
    const insertion = start === end ? after.slice(start, start + delta) : ''
    const quote =
        insertion &&
        entities.find((e) => e.type === 'blockquote' && (e.offset === start || e.offset + e.length === start))
    const result: PostEntity[] = []
    for (const entity of entities) {
        let left = entity.offset
        let right = left + entity.length
        if (left >= end) {
            left += delta
            right += delta
        } else if (right > start) {
            // A paste over several spans must not transfer their styles to unrelated text.
            if (left >= start && right <= end && (left !== start || right !== end)) continue
            if (left > start) left = end + delta
            right = right < end ? start : right + delta
        }
        if (quote && quote.offset === start && entity.offset === start)
            left = start + insertion.lastIndexOf('\n') + 1
        if (quote && quote.offset !== start && right === start) right += insertion.split('\n', 1)[0].length
        if (right <= left || !after.slice(left, right).trim()) continue
        if (entity.type === 'blockquote') {
            if (left > 0 && after[left - 1] !== '\n') continue
            if (right < after.length && after[right] !== '\n') continue
        }
        result.push({ ...entity, offset: left, length: right - left })
    }
    return result.sort(order)
}

export function TelegramPost({
    text,
    entities = [],
    children,
}: {
    text: string
    entities?: PostEntity[]
    children?: ReactNode
}) {
    const ranges = entities
        .filter((e) => e.offset >= 0 && e.length > 0 && e.offset + e.length <= text.length)
        .sort(order)
    const styles = ranges.filter((e) => e.type !== 'blockquote')

    // Clip inline styles to each block. This also handles a single bold or
    // italic span enclosing an entire quotation and the paragraphs around it.
    function inline(from: number, to: number, first = 0): ReactNode {
        const parts: ReactNode[] = []
        let cursor = from
        for (let i = first; i < styles.length; i++) {
            const e = styles[i]
            const start = Math.max(from, e.offset)
            const end = Math.min(to, e.offset + e.length)
            if (start >= to) break
            if (start < cursor || end <= start) continue
            parts.push(text.slice(cursor, start))
            const Tag = e.type === 'bold' ? 'strong' : e.type === 'italic' ? 'em' : 'u'
            parts.push(<Tag key={i}>{inline(start, end, i + 1)}</Tag>)
            cursor = end
        }
        parts.push(text.slice(cursor, to))
        return parts
    }

    let cursor = 0
    const blocks: ReactNode[] = []
    for (const e of ranges) {
        if (e.type !== 'blockquote' || e.offset < cursor) continue
        const end = e.offset + e.length
        blocks.push(inline(cursor, e.offset))
        blocks.push(
            <blockquote key={e.offset}>
                <Quote size={14} aria-hidden />
                {inline(e.offset, end)}
            </blockquote>,
        )
        cursor = end
    }
    return (
        <div className="pub-copy pub-telegram">
            {blocks}
            {inline(cursor, text.length)}
            {children}
        </div>
    )
}
