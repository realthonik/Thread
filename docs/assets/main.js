(function () {
	"use strict";

	// ---- Mobile navigation ----
	var toggle = document.querySelector(".menu-toggle");
	var nav = document.querySelector(".docs-nav");
	var scrim = document.querySelector(".scrim");

	function setMenu(open) {
		if (!toggle || !nav) return;
		nav.classList.toggle("open", open);
		if (scrim) {
			scrim.hidden = false;
			scrim.classList.toggle("open", open);
		}
		toggle.setAttribute("aria-expanded", String(open));
	}

	if (toggle && nav) {
		toggle.addEventListener("click", function () {
			setMenu(!nav.classList.contains("open"));
		});
		if (scrim) scrim.addEventListener("click", function () { setMenu(false); });
		nav.querySelectorAll("a").forEach(function (link) {
			link.addEventListener("click", function () { setMenu(false); });
		});
		document.addEventListener("keydown", function (event) {
			if (event.key === "Escape") setMenu(false);
		});
	}

	// ---- "On this page" table of contents ----
	var toc = document.querySelector(".toc");
	var article = document.querySelector(".article");
	if (toc && article) {
		var headings = Array.prototype.slice.call(article.querySelectorAll("h2"));
		if (headings.length > 1) {
			var list = toc.querySelector("ol");
			var links = [];
			headings.forEach(function (heading) {
				if (!heading.id) {
					heading.id = heading.textContent
						.toLowerCase()
						.replace(/[^a-z0-9]+/g, "-")
						.replace(/^-+|-+$/g, "");
				}
				var item = document.createElement("li");
				var link = document.createElement("a");
				link.href = "#" + heading.id;
				link.innerHTML = heading.innerHTML;
				item.appendChild(link);
				list.appendChild(item);
				links.push(link);
			});
			toc.hidden = false;

			var update = function () {
				var offset = 120;
				var current = 0;
				headings.forEach(function (heading, index) {
					if (heading.getBoundingClientRect().top - offset <= 0) current = index;
				});
				links.forEach(function (link, index) {
					link.classList.toggle("current", index === current);
				});
			};
			var ticking = false;
			window.addEventListener("scroll", function () {
				if (ticking) return;
				ticking = true;
				window.requestAnimationFrame(function () {
					update();
					ticking = false;
				});
			}, { passive: true });
			update();
		}
	}

	// ---- Copy buttons (home page) ----
	document.querySelectorAll(".copy-button").forEach(function (button) {
		button.addEventListener("click", function () {
			var target = document.getElementById(button.dataset.copy);
			if (!target) return;
			var reset = function () {
				button.textContent = "Copy";
				button.classList.remove("copied");
			};
			navigator.clipboard.writeText(target.innerText).then(function () {
				button.textContent = "Copied";
				button.classList.add("copied");
				setTimeout(reset, 1600);
			}, function () {
				button.textContent = "Select";
				setTimeout(reset, 1600);
			});
		});
	});
})();
