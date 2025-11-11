#!/bin/sh

# listdeps.sh: list dependacies of an installed package on Slackware
#              Linux

# 2007/12/03 Sylvain Robitaille.

if [ ! -r /etc/slackware-version ]; then
  echo "This program should run on a recent Slackware Linux system"
  exit 1
fi

if [ $# -lt 1 ]; then
  echo "usage: `basename $0` packagename [...]"
  exit 1
fi

# Create unique tempfiles: NOTE this method *could* lose a race,
# but is good enough for most non-root use ...
tmpfile1=/tmp/`basename $0`.`date +%Y%m%d.%H%M%S`.$$
while [ -e $tmpfile1 ]; do
   sleep 1
   tmpfile1=/tmp/`basename $0`.`date +%Y%m%d.%H%M%S`.$$
done
touch $tmpfile1
chmod 700 $tmpfile1

tmpfile2=/tmp/`basename $0`.`date +%Y%m%d.%H%M%S`.$$
while [ -e $tmpfile2 ]; do
   sleep 1
   tmpfile2=/tmp/`basename $0`.`date +%Y%m%d.%H%M%S`.$$
done
touch $tmpfile2
chmod 700 $tmpfile2

# List dependancies of all requested packages:
while [ $1 ]; do
   [ -f /var/adm/packages/$1-[0-9][0-9\.]*.* ] && \
   ldd `grep -h bin/ /var/adm/packages/$1-[0-9][0-9\.]*.* |\
           grep -v '/$' |\
           sed 's%^%/%'` 2>/dev/null |\
      grep -v ^/ |\
      awk '{print $3}' |\
      grep ^/ |\
      sed 's%^/%%' |\
      sort -u >> $tmpfile1
   shift
done

for l in `cat $tmpfile1`; do
   grep -rl $l /var/adm/packages |\
      sed 's%^/var/adm/packages/%%' >> $tmpfile2
done

sort -u $tmpfile2
rm $tmpfile1 $tmpfile2

