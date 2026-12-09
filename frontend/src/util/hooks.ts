import type { Theme } from "~/util/dom";
import { useCallback, useState } from "react";
import { useLocation } from "react-router";
import { useEventListener } from "@reactuses/core";
import { useAtom } from "jotai/react";
import { atom } from "jotai/vanilla";
import { debounce, isEqual } from "lodash";
import { router } from "~/App";
import { getAtom, setAtom, subAtom } from "~/util/atoms";
import { getTheme } from "~/util/dom";
import { sleep } from "~/util/misc";

/** check if value changed from previous render */
export const useChanged = <Value>(value: Value) => {
  const [prev, setPrev] = useState<Value>();
  const changed = !isEqual(prev, value);
  if (changed) setPrev(value);
  return changed;
};

/** use root css vars reactively */
export const useTheme = () => {
  /** set of theme variable keys and values */
  const [theme, setTheme] = useState<Theme>({});

  /** update theme vars */
  const update = useCallback(() => setTheme(getTheme()), []);

  /** when document done loading */
  useEventListener("load", update, window);
  /** when fonts done loading */
  useEventListener("loadingdone", update, document.fonts);

  return theme;
};

/** global copy of search url params that updates instantly */
const urlAtom = atom(new URLSearchParams(window.location.search));

/** when atom changes */
subAtom(
  urlAtom,
  /** update actual url search params (debounced) */
  debounce(() => {
    const old = new URLSearchParams(router.state.location.search);
    const _new = getAtom(urlAtom);
    /** only navigate if url actually changed */
    if (!isEqual(old.toString(), _new.toString()))
      router.navigate({ search: _new.toString() });
  }, 1000),
);

/** when route changes */
sleep().then(() =>
  router.subscribe((to) => {
    const old = getAtom(urlAtom);
    const _new = new URLSearchParams(to.location.search);
    if (!isEqual(old.toString(), _new.toString())) setAtom(urlAtom, _new);
  }),
);

/** debounced version of useSearchParams */
export const useDebouncedParams = () => {
  const [url, setUrl] = useAtom(urlAtom);
  const { search } = useLocation();
  const debounced = new URLSearchParams(search);

  /** convenience set wrapper func */
  const set = useCallback(
    (func: (params: URLSearchParams) => void) => {
      setUrl((params) => {
        /** make new object to trigger re-render */
        params = new URLSearchParams(params);
        func(params);
        return params;
      });
    },
    [setUrl],
  );

  return [url, set, debounced] as const;
};
