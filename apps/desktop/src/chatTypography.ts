import { createContext, createElement, type ReactNode } from 'react';

/** Refresh font-dependent chat layout even when its outer dimensions stay fixed. */
export const ChatFontSize = createContext(14);

/** Base direction of chat prose, not application chrome or technical runs. */
export const ChatTextDirection = createContext<'ltr' | 'rtl'>('ltr');

/** Chat typography and direction follow a config echo together. */
export function ChatTypography({
  fontSize,
  direction,
  children,
}: {
  fontSize: number;
  direction: 'ltr' | 'rtl';
  children: ReactNode;
}) {
  return createElement(
    ChatTextDirection,
    { value: direction },
    createElement(ChatFontSize, { value: fontSize }, children),
  );
}
