import { useLayoutEffect, useState } from 'react'
import { createPortal } from 'react-dom'
import { FileText, Image, Sheet, X } from 'lucide-react'
import { size } from './shared'
import { Modal } from './ui'

export type ChatFile = { name: string; size: number }
export const maxFiles = 4
const extensions = (
    'png jpg jpeg webp pdf docx xlsx txt md csv tsv json jsonl log ' +
    'py ts tsx js jsx html css sql yaml yml xml c h cpp hpp rs java go sh toml'
).split(' ')
export const fileAccept = 'image/png,image/jpeg,image/webp,' + extensions.map((ext) => '.' + ext).join(',')
const isImage = (file: ChatFile) => /\.(png|jpe?g|webp)$/i.test(file.name)

const problems: Record<string, string> = {
    invalid_attachment: 'Проверьте название, формат и размер файла.',
    attachments_too_large: 'Общий размер файлов не должен превышать 6 МБ.',
    attachment_unreadable: 'Не удалось прочитать вложение. Проверьте формат файла. Для PDF нужен текстовый слой.',
    attachment_text_too_long:
        'Слишком много текста во вложениях. Пришлите нужный фрагмент или разделите документ.',
    attachment_failed: 'Не удалось обработать вложения. Попробуйте отправить их по одному.',
}

export function fileProblem(code?: string | null, files?: ChatFile[]) {
    if (code === 'attachment_failed' && files?.some(isImage))
        return 'Не удалось обработать вложение. Для фото нужна модель, которая понимает изображения.'
    return code ? problems[code] : undefined
}

export function validateFiles(files: File[]) {
    if (files.length > maxFiles) return 'К сообщению можно прикрепить до 4 файлов.'
    if (files.reduce((total, file) => total + file.size, 0) > 6 * 1024 * 1024)
        return problems.attachments_too_large
    for (const file of files) {
        if (!file.size) return 'Файл «' + file.name + '» пуст.'
        if (size(file.name) > 255 || file.name.lastIndexOf('.') === 0 || /[\x00-\x1f\x7f:\\/]/.test(file.name))
            return 'Переименуйте файл и добавьте его заново.'
        const ext = /\.(\w+)$/.exec(file.name)?.[1].toLowerCase()
        if (!ext || !extensions.includes(ext)) {
            return (
                'Формат файла «' +
                file.name +
                '» не поддерживается. Выберите изображение PNG, JPEG, WebP, документ PDF, DOCX, XLSX или текстовый файл.'
            )
        }
    }
}

function encodeFile(file: File) {
    return new Promise<{ name: string; base64: string }>((resolve, reject) => {
        const reader = new FileReader()
        reader.onerror = reader.onabort = () =>
            reject(new Error('Не удалось открыть «' + file.name + '». Добавьте файл заново.'))
        reader.onload = () => {
            const data = String(reader.result)
            resolve({ name: file.name, base64: data.slice(data.indexOf(',') + 1) })
        }
        reader.readAsDataURL(file)
    })
}

// Keep native files in the unsent draft. Read them for the request only on explicit submit.
export function encodeFiles(files: File[]) {
    return Promise.all(files.map(encodeFile))
}

function ImagePreview({ file }: { file: File }) {
    const [url, setUrl] = useState('')
    const [open, setOpen] = useState(false)
    useLayoutEffect(() => {
        const source = URL.createObjectURL(file)
        setUrl(source)
        return () => URL.revokeObjectURL(source)
    }, [file])

    if (!url) return <Image size={20} aria-hidden />
    return (
        <>
            <button
                type="button"
                className="chat-thumbnail"
                aria-label={'Увеличить ' + file.name}
                onClick={() => setOpen(true)}
            >
                <img src={url} alt="" draggable={false} onError={() => setUrl('')} />
            </button>
            {open &&
                createPortal(
                    <Modal label={file.name} style="chat-photo" close={() => setOpen(false)}>
                        <img src={url} alt={file.name} />
                    </Modal>,
                    document.body,
                )}
        </>
    )
}

function fileSize(bytes: number) {
    if (bytes < 1024) return bytes + ' Б'
    const mb = bytes >= 1024 * 1024
    return (
        (bytes / (mb ? 1024 * 1024 : 1024)).toLocaleString('ru-RU', { maximumFractionDigits: 1 }) +
        (mb ? ' МБ' : ' КБ')
    )
}

export function ChatFiles({
    files,
    remove,
    disabled,
}: {
    files?: ChatFile[]
    remove?: (index: number) => void
    disabled?: boolean
}) {
    if (!files?.length) return null
    return (
        <ul className="chat-files" aria-label="Вложения">
            {files.map((file, index) => {
                const image = isImage(file)
                const Icon = image ? Image : /\.(csv|tsv|xlsx)$/i.test(file.name) ? Sheet : FileText
                return (
                    <li key={file.name + '-' + index} className="chat-file">
                        {image && file instanceof File ? (
                            <ImagePreview file={file} />
                        ) : (
                            <Icon size={20} aria-hidden />
                        )}
                        <div>
                            <bdi title={file.name}>{file.name}</bdi>
                            <small>{fileSize(file.size)}</small>
                        </div>
                        {remove && (
                            <button
                                type="button"
                                className="icon-btn"
                                disabled={disabled}
                                aria-label={'Убрать ' + file.name}
                                onClick={() => remove(index)}
                            >
                                <X size={16} />
                            </button>
                        )}
                    </li>
                )
            })}
        </ul>
    )
}
