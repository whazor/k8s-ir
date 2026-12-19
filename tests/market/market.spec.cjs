const {test, expect} = require("@playwright/test");

test("Market remembers checked and removed items after reload", async ({page}) => {
  await page.goto("/preview");
  const list = page.frameLocator('iframe[title="Market list"]');
  const items = list.getByRole("listitem").locator("label");
  const remaining = list.locator("#count");
  const apples = list.getByRole("checkbox", {name: "Apples"});

  const groceries = ["Sourdough", "Cherry tomatoes", "Fresh basil"];
  await expect(items).toHaveText(groceries);
  await expect(list.getByRole("checkbox", {name: "Fresh basil"})).toBeChecked();
  await expect(remaining).toHaveText("2 items left");

  await list.getByRole("textbox", {name: "Item"}).fill("Apples");
  await list.getByRole("button", {name: "Add"}).click();
  await expect(remaining).toHaveText("3 items left");
  await expect(apples).not.toBeChecked();

  await apples.click();
  await expect(remaining).toHaveText("2 items left");
  await page.reload();
  await expect(items).toHaveText([...groceries, "Apples"]);
  await expect(apples).toBeChecked();

  await list.getByRole("button", {name: "Remove Apples"}).click();
  await expect(apples).toHaveCount(0);
  await page.reload();
  await expect(remaining).toHaveText("2 items left");
  await expect(items).toHaveText(groceries);
});
