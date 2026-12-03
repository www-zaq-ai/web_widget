/*!
 * MIT License
 * Copyright (c) 2026 AgentbaseAI Inc.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */
// Adapted from https://r.assistant-ui.com/base/attachment.json
// Controlled opening, localized labels, and content/footer slots integrate authenticated files.
import { useState, type ComponentProps, type FC, type ReactNode } from "react";
import { Dialog, DialogContent, DialogTitle } from "./dialog";
import { cn } from "./utils";

type AttachmentPreviewProps = {
  src: string;
  name: string;
};

const AttachmentPreview: FC<AttachmentPreviewProps> = ({ src, name }) => {
  const [isLoaded, setIsLoaded] = useState(false);
  return (
    // A picture wrapper marks a deliberate native img for the Next.js lint, because
    // next/image needs per-host config for runtime URLs and only exists in Next.js.
    <picture className="contents">
      <img
        src={src}
        alt={`Preview of ${name}`}
        className={cn(
          "block h-auto max-h-[80vh] w-auto max-w-full rounded-sm object-contain transition-opacity duration-300 motion-reduce:transition-none",
          isLoaded
            ? "aui-attachment-preview-image-loaded opacity-100"
            : "aui-attachment-preview-image-loading opacity-0",
        )}
        onLoad={() => setIsLoaded(true)}
      />
    </picture>
  );
};

type AttachmentPreviewDialogProps = {
  src?: string;
  name: string;
  title: string;
  closeLabel: string;
  open: boolean;
  onOpenChange: (open: boolean) => void;
  content?: ReactNode;
  footer?: ReactNode;
  onCloseAutoFocus?: ComponentProps<typeof DialogContent>["onCloseAutoFocus"];
  portalContainer?: ComponentProps<typeof DialogContent>["portalContainer"];
};

export function AttachmentPreviewDialog({ src, name, title, closeLabel, open, onOpenChange, content, footer, onCloseAutoFocus, portalContainer }: AttachmentPreviewDialogProps) {
  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent
        aria-describedby={undefined}
        closeLabel={closeLabel}
        onCloseAutoFocus={onCloseAutoFocus}
        onOpenAutoFocus={event => {
          event.preventDefault();
          (event.target as HTMLElement).querySelector<HTMLButtonElement>('[data-slot="dialog-close"]')?.focus();
        }}
        portalContainer={portalContainer}
        className="aui-attachment-preview-dialog-content text-foreground [&>button]:bg-foreground/60 [&>button]:hover:bg-foreground/80 [&_svg]:text-background p-2 sm:max-w-3xl [&>button]:rounded-full [&>button]:p-1 [&>button]:opacity-100 [&>button]:ring-0!"
      >
        <DialogTitle className="aui-sr-only sr-only">{title}</DialogTitle>
        <div className="aui-attachment-preview bg-background relative mx-auto flex max-h-[80dvh] w-full items-center justify-center overflow-hidden rounded-sm">
          {content ?? (src && <AttachmentPreview src={src} name={name} />)}
        </div>
        {footer}
      </DialogContent>
    </Dialog>
  );
}
