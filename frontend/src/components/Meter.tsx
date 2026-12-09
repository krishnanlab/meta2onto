import type { ComponentProps } from "react";
import clsx from "clsx";

type Props = {
  value: number;
  min?: number;
  max?: number;
} & ComponentProps<"div">;

export default function Meter({
  value,
  min = 0,
  max = 1,
  className,
  ...props
}: Props) {
  return (
    <label className="contents">
      <div
        tabIndex={0}
        className={clsx(
          "grid size-12 shrink-0 place-items-center rounded-full",
          className,
        )}
        style={{
          backgroundColor: `color-mix(in hsl, transparent, var(--color-theme) ${10 * value ** 2}%)`,
        }}
        {...props}
      >
        <span>{(100 * value).toFixed(0)}%</span>
      </div>
      <meter className="sr-only" {...{ value, min, max }} />
    </label>
  );
}
