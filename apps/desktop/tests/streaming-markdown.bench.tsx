// @vitest-environment jsdom
import { flushSync } from 'react-dom';
import { createRoot, type Root } from 'react-dom/client';
import { bench, describe } from 'vitest';
import { Markdown } from '../src/Markdown';

// Both paths receive a changing source. The fixture has no links or previews
// whose lookups would differ between streaming and settled messages.
for (const size of [32, 2048, 4096]) {
  const prefix = '*(End.)*\n\n*(Done.)*\n\n'.repeat(size / 2);
  describe(`${size} paragraphs with a growing tail`, () => {
    for (const streaming of [false, true]) {
      const container = document.createElement('div');
      let root: Root;
      let revision = 0;
      function append() {
        const text = prefix + '*More.*\n\n'.repeat(revision++ % 64);
        flushSync(() => root.render(<Markdown text={text} streaming={streaming} />));
      }
      bench(streaming ? 'incremental' : 'full', append, {
        setup: () => {
          root = createRoot(container);
          revision = 0;
          append();
          if (container.querySelectorAll('em').length !== size)
            throw new Error('Incomplete message');
        },
        teardown: () => root.unmount(),
      });
    }
  });
}
