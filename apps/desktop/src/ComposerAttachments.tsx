import { invoke } from '@tauri-apps/api/core';
import { useContext } from 'react';
import { isPicture, isVideo, localPreview, pathReference } from './attachmentPreviews';
import type { AttachmentFilePreview } from './filePreviews';
import { FileHost, Files } from './hooks';
import { ImagePreview } from './ImagePreview';
import { FileCard } from './MessageAttachments';
import type { Attachment } from './types';
import { VideoPlayBadge, VideoPreview } from './VideoPreview';

/** A file on its way to the thread's host, shown from the moment it lands in the composer. */
export interface Upload {
  id: string;
  name: string;
  mediaType: string;
  /** The picture as a data: URL, once it has been read. */
  preview?: string;
  /** Bounded preview of a non-picture file while uploading. */
  filePreview?: AttachmentFilePreview;
}

/**
 * What the next message will carry: a thumbnail of each picture, which
 * enlarges on a click, and a card for each other file (and for a picture
 * that cannot be shown), each with a button that takes it out. A file
 * still uploading shows dimmed with a spinner.
 */
export function ComposerAttachments({
  attachments,
  uploading,
  locked,
  remove,
  fail,
}: {
  attachments: readonly Attachment[];
  uploading: readonly Upload[];
  /** The message is being sent: nothing can be taken out. */
  locked: boolean;
  remove(attachment: Attachment): void;
  fail(error: unknown): void;
}) {
  const files = useContext(Files);
  // The composer saves each file on the thread's host.
  const host = useContext(FileHost);
  if (!attachments.length && !uploading.length) return null;
  const here = files.local && host === null;
  const card = (attachment: Attachment) => (
    <FileCard
      attachment={attachment}
      title={here ? `Open ${attachment.name}` : attachment.name}
      open={
        here
          ? () => void invoke('open_attachment', { path: attachment.path }).catch(fail)
          : undefined
      }
    />
  );
  return (
    // Enlarging a picture steps through the others with the arrow keys.
    <ul className="tray" aria-label="Attachments" data-image-gallery="">
      {attachments.map((attachment) => (
        <li key={attachment.path} className="attachment-tile">
          {isPicture(attachment.mediaType) ? (
            <ImagePreview
              src={localPreview(attachment.path) ?? pathReference(attachment.path)}
              alt={attachment.name}
              name={attachment.name}
              host={host}
              variant="attachment"
              fallback={card(attachment)}
            />
          ) : isVideo(attachment.mediaType) ? (
            <VideoPreview
              src={pathReference(attachment.path)}
              alt={attachment.name}
              name={attachment.name}
              host={host}
              variant="attachment"
              fallback={card(attachment)}
            />
          ) : (
            card(attachment)
          )}
          {/* What the message can call it: `@Image 1`. */}
          {isPicture(attachment.mediaType) && /^Image \d+$/.test(attachment.name) && (
            <span className="attachment-label" aria-hidden="true">
              {attachment.name}
            </span>
          )}
          <button
            type="button"
            className="attachment-remove"
            aria-label={`Remove attachment ${attachment.name}`}
            title="Remove"
            disabled={locked}
            onClick={() => {
              remove(attachment);
            }}
          >
            <svg viewBox="0 0 10 10" aria-hidden="true">
              <path d="m2.75 2.75 4.5 4.5m0-4.5-4.5 4.5" />
            </svg>
          </button>
        </li>
      ))}
      {uploading.map((upload) => (
        <li
          key={upload.id}
          className="attachment-tile"
          aria-busy="true"
          aria-label={`Uploading ${upload.name}`}
        >
          {isPicture(upload.mediaType) ? (
            // A plain picture: it enlarges once it has landed and stays put.
            <span className="attachment-upload-thumb">
              {upload.preview && <img src={upload.preview} alt={upload.name} />}
            </span>
          ) : isVideo(upload.mediaType) ? (
            <span className="attachment-upload-thumb video-upload-thumb">
              <span className="video-poster-placeholder" aria-hidden="true" />
              <VideoPlayBadge />
            </span>
          ) : (
            <FileCard
              attachment={{ path: '', name: upload.name, mediaType: upload.mediaType }}
              previewOverride={upload.filePreview}
            />
          )}
          <span className="attachment-progress" aria-hidden="true" />
        </li>
      ))}
    </ul>
  );
}
