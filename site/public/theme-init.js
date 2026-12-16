(() => {
  let savedTheme;
  try {
    savedTheme = window.localStorage.getItem("clipnest-theme");
  } catch {
    savedTheme = null;
  }
  const dark =
    savedTheme === "dark" ||
    (savedTheme !== "light" && window.matchMedia("(prefers-color-scheme: dark)").matches);
  document.documentElement.classList.toggle("dark", dark);
})();
