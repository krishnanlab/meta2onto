import type { Atom, PrimitiveAtom, SetStateAction } from "jotai";
import type z from "zod";
import { getDefaultStore } from "jotai";
import { atomWithStorage } from "jotai/vanilla/utils";
import { debounce } from "lodash";

/** convenient store-less atom getter */
export const getAtom = <Value>(atom: Atom<Value>) =>
  getDefaultStore().get(atom);

/** convenient store-less atom setter */
export const setAtom = <Value>(
  atom: PrimitiveAtom<Value>,
  update: SetStateAction<Value>,
) => {
  getDefaultStore().set(atom, update);
  return getAtom(atom);
};

/** convenient store-less atom subscriber */
export const subAtom = <Value>(atom: Atom<Value>, callback: () => void) =>
  getDefaultStore().sub(atom, callback);

/** storage atom with type-safe get */
export const storageAtom = <Schema extends z.ZodType>(
  key: string,
  initial: z.infer<Schema>,
  schema: Schema,
) =>
  atomWithStorage(
    key,
    initial,
    {
      /** type-safe get */
      getItem: (key, initial): z.infer<Schema> => {
        const value = localStorage.getItem(key);
        if (!value) {
          console.debug(`No value for storage key "${key}"`);
          return initial;
        }
        try {
          return schema.parse(JSON.parse(localStorage.getItem(key) ?? ""));
        } catch (error) {
          console.groupCollapsed(
            `Error parsing storage key "${key}", clearing`,
          );
          console.warn(error);
          console.groupEnd();
          localStorage.removeItem(key);
          return initial;
        }
      },
      setItem: debounce(
        (key, value) => localStorage.setItem(key, JSON.stringify(value)),
        500,
      ),
      removeItem: localStorage.removeItem,
    },
    { getOnInit: true },
  );
