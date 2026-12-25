// What the client's tests take from the SDK's page (packages/ts/src/items.ts).
//
// These tests run on node alone, which strips a TypeScript file's types but
// looks for an import by the name it is written with. The SDK's files name
// each other by what they compile to (`./serde.js`, as a project's own type
// check asks), and the file there is `serde.ts`: a hook names it, for the
// SDK's sources only. What runs a project's handlers does the same itself.
import { registerHooks } from 'node:module'

const sdkSource = new URL('../../ts/src/', import.meta.url).href

registerHooks({
  resolve(specifier, context, nextResolve) {
    const fromSdk = context.parentURL?.startsWith(sdkSource) ?? false
    const relative = specifier.startsWith('./') || specifier.startsWith('../')
    if (!fromSdk || !relative) return nextResolve(specifier, context)
    return nextResolve(specifier.replace(/\.js$/, '.ts'), context)
  },
})

// Not a static import: those are resolved before the hook is there.
export const {
  pageMake,
  pagePushUnchecked,
  pageSeal,
  value,
} = await import('../../ts/src/items.ts')
