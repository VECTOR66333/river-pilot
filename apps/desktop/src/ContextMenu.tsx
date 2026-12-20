import { type ReactNode, type RefObject, useLayoutEffect, useRef } from 'react';
import { focusPopup } from './inputModality';

const EDGE = 8;

/**
 * A menu opened at a pointer position. It opens down and right from (`x`, `y`), flips up or
 * left where it would leave the viewport, and scrolls when taller than the viewport. It
 * re-places itself whenever its size changes, so an expanded submenu stays on screen too.
 * With `end` it opens down and left, its right edge at `x`.
 */
export function ContextMenu({
  x,
  y,
  end = false,
  ref,
  className,
  label,
  tabIndex,
  focusOnOpen,
  activeDescendant,
  children,
}: {
  x: number;
  y: number;
  end?: boolean;
  ref?: RefObject<HTMLDivElement | null>;
  className?: string;
  label?: string;
  tabIndex?: number;
  /** Simple status menus use default focus and arrow navigation. Other menus own their keys. */
  focusOnOpen?: boolean;
  activeDescendant?: string;
  children: ReactNode;
}) {
  const own = useRef<HTMLDivElement>(null);
  const menu = ref ?? own;
  useLayoutEffect(() => {
    if (!focusOnOpen) return;
    const element = menu.current!;
    focusPopup(element, element.querySelector<HTMLElement>('[role="menuitem"]:not(:disabled)'));
  }, [focusOnOpen, menu]);
  useLayoutEffect(() => {
    const element = menu.current!;
    const place = () => {
      element.style.left = '0px';
      element.style.top = '0px';
      element.style.maxHeight = `${window.innerHeight - 2 * EDGE}px`;
      const { width, height } = element.getBoundingClientRect();
      element.style.left = `${end ? Math.max(EDGE, x - width) : fit(x, width, window.innerWidth)}px`;
      element.style.top = `${fit(y, height, window.innerHeight)}px`;
    };
    place();
    const observer = new ResizeObserver(place);
    observer.observe(element);
    return () => observer.disconnect();
  }, [menu, x, y, end]);
  return (
    <div
      ref={menu}
      className={className ? `context-menu ${className}` : 'context-menu'}
      role="menu"
      aria-label={label}
      tabIndex={focusOnOpen ? -1 : tabIndex}
      onKeyDown={
        focusOnOpen
          ? (event) => {
              const direction = event.key === 'ArrowDown' ? 1 : event.key === 'ArrowUp' ? -1 : 0;
              if (!direction || event.defaultPrevented) return;
              const items = [
                ...event.currentTarget.querySelectorAll<HTMLElement>(
                  'button:not(:disabled), a[href]',
                ),
              ];
              if (!items.length) return;
              const index = items.indexOf(document.activeElement as HTMLElement);
              event.preventDefault();
              event.stopPropagation();
              const start = index < 0 && direction < 0 ? 0 : index;
              items[(start + direction + items.length) % items.length].focus();
            }
          : undefined
      }
      aria-activedescendant={activeDescendant}
    >
      {children}
    </div>
  );
}

function fit(pointer: number, size: number, viewport: number) {
  if (pointer + size <= viewport - EDGE) return pointer;
  return Math.max(EDGE, pointer - size);
}
